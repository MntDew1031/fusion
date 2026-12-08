import assert from "node:assert/strict";
import { test } from "node:test";
import { mkdtemp, writeFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  AuthenticatedCliChild,
  CliEnduranceMockServer,
  CANARY_CLI_SECRETS,
} from "./support/cli-endurance";

const repositoryRoot = fileURLToPath(new URL("../../../..", import.meta.url));
const cliPath = fileURLToPath(new URL("../cli.ts", import.meta.url));
const loaderPath = fileURLToPath(new URL("../../../../scripts/register-ts-test-loader.mjs", import.meta.url));

test("real CLI child enforces 128-generation bound with invalid-request and admits fixture-controlled reconnect", async (context) => {
  const server = new CliEnduranceMockServer();
  await server.start();
  context.after(async () => {
    await server.close();
  });

  // 1. Spawn real authenticated CLI child process (Child 1)
  let child1Joined = false;
  const child1 = await AuthenticatedCliChild.spawn({
    repositoryRoot,
    cliPath,
    loaderPath,
  });

  context.after(async () => {
    if (!child1Joined) {
      try {
        await child1.join(2000);
      } catch {
        await child1.terminateAndJoin();
      }
    }
  });

  // 2. Execute 128 sequential successful generations in Child 1
  const responses: { reqId: string; text: string; finishReason: unknown }[] = [];
  for (let i = 1; i <= 128; i++) {
    const reqId = `cli_req_${i.toString().padStart(3, "0")}`;
    const expectedText = `CLI generation ${i} accepted`;

    const res = await child1.sendGenerate(
      reqId,
      `Step ${i} prompt`,
      server.baseUrl,
      CANARY_CLI_SECRETS.API_KEY,
    );

    assert.equal(res.terminal.type, "result", `Request ${i} must succeed`);
    assert.equal(res.terminal.finishReason, "stop", `Request ${i} finishReason must be 'stop'`);
    assert.equal(res.text, expectedText, `Request ${i} text must match expected unique response`);
    assert.deepEqual(res.deltas, [expectedText], `Request ${i} deltas must match expected content`);

    responses.push({
      reqId,
      text: res.text,
      finishReason: res.terminal.finishReason,
    });
  }

  // 3. Assert exact terminal count and response ordering across all 128 generations
  assert.equal(responses.length, 128, "Must record exactly 128 successful responses");
  for (let i = 1; i <= 128; i++) {
    assert.equal(responses[i - 1].reqId, `cli_req_${i.toString().padStart(3, "0")}`);
    assert.equal(responses[i - 1].text, `CLI generation ${i} accepted`);
    assert.equal(responses[i - 1].finishReason, "stop");
  }

  // 4. Assert exact HTTP attempt count and provider Authorization header verification
  assert.equal(server.httpAttemptCount, 128, "All 128 generations must make exactly one HTTP attempt");
  assert.deepEqual(
    server.authVerificationStats,
    { verified: 128, mismatches: 0 },
    "All 128 generations must carry verified Authorization header without mismatches",
  );

  // 5. Assert bounded listeners on child pipes
  assert.equal(child1.child.stdout?.listenerCount("data"), 1, "Must maintain exactly one stdout listener");
  assert.equal(child1.child.stderr?.listenerCount("data"), 1, "Must maintain exactly one stderr listener");

  // 6. Send Request 129: must be rejected with invalid-request before any HTTP call
  const req129 = await child1.sendGenerate(
    "cli_req_129",
    "Step 129 prompt beyond bound",
    server.baseUrl,
    CANARY_CLI_SECRETS.API_KEY,
  );

  assert.equal(req129.terminal.type, "failure", "Request 129 must fail");
  assert.equal(req129.terminal.code, "invalid-request", "Request 129 must return code 'invalid-request'");
  assert.equal(req129.terminal.message, "Start a new runtime session.", "Request 129 must instruct starting new session");
  assert.equal(req129.terminal.finishReason, undefined, "Failure must not have finishReason");
  assert.equal(req129.deltas.length, 0, "Request 129 must not emit any deltas");

  // 7. Verify NO extra HTTP call was made for request 129
  assert.equal(
    server.httpAttemptCount,
    128,
    "Request 129 must be rejected by protocol without dispatching an HTTP request",
  );

  // 8. Close stdin and await actual child close / pipe drain
  const exit1 = await child1.join(5000);
  child1Joined = true;
  assert.equal(exit1.code, 78, "Rejected protocol session must cause CLI child to exit with code 78");
  assert.equal(exit1.stderr, "", "CLI child stderr must remain clean");
  assert.equal(exit1.signal, null, "Child 1 must exit normally without uncaught signals");

  // 9. Fixture-controlled reconnect: spawn fresh Child 2 with fresh handshake and sequence
  let child2Joined = false;
  const child2 = await AuthenticatedCliChild.spawn({
    repositoryRoot,
    cliPath,
    loaderPath,
  });

  context.after(async () => {
    if (!child2Joined) {
      try {
        await child2.join(2000);
      } catch {
        await child2.terminateAndJoin();
      }
    }
  });

  // 10. Execute first request on fresh Child 2
  const reqChild2 = await child2.sendGenerate(
    "child2_req_001",
    "Child 2 step 1 prompt",
    server.baseUrl,
    CANARY_CLI_SECRETS.API_KEY,
  );

  assert.equal(reqChild2.terminal.type, "result", "Child 2 first request must succeed");
  assert.equal(reqChild2.terminal.text, "CLI generation 129 accepted", "Child 2 receives response from HTTP request 129");
  assert.equal(reqChild2.terminal.finishReason, "stop");
  assert.equal(server.httpAttemptCount, 129, "HTTP count must now be 129");
  assert.deepEqual(server.authVerificationStats, { verified: 129, mismatches: 0 });

  // 11. Clean close and join on Child 2
  const exit2 = await child2.join(5000);
  child2Joined = true;
  assert.equal(exit2.code, 0, "Cleanly closed Child 2 must exit with code 0");
  assert.equal(exit2.stderr, "", "Child 2 stderr must remain clean");
  assert.equal(exit2.signal, null, "Child 2 must exit normally without uncaught signals");

  assert.equal(child1.pendingCount, 0);
  assert.equal(child2.pendingCount, 0);

  // 12. Narrow canary assertion: stderr only; API keys intentionally travel on authenticated stdin.
  assert.equal(exit1.stderr.includes(CANARY_CLI_SECRETS.API_KEY), false);
  assert.equal(exit2.stderr.includes(CANARY_CLI_SECRETS.API_KEY), false);
});

test("pending CLI generation rejects on deadline and joins the killed original child", async (context) => {
  const server = new CliEnduranceMockServer(true);
  await server.start();
  context.after(() => server.close());
  const child = await AuthenticatedCliChild.spawn({ repositoryRoot, cliPath, loaderPath });
  context.after(() => child.terminateAndJoin());
  await assert.rejects(child.sendGenerate("deadline", "held", server.baseUrl, CANARY_CLI_SECRETS.API_KEY, 200), /generation timed out/);
  assert.equal(child.pendingCount, 0);
  await child.terminateAndJoin();
  assert.equal(child.isClosed, true);
});

test("abrupt original child exit rejects its pending generation", async (context) => {
  const server = new CliEnduranceMockServer(true);
  await server.start();
  context.after(() => server.close());
  const child = await AuthenticatedCliChild.spawn({ repositoryRoot, cliPath, loaderPath });
  context.after(() => child.terminateAndJoin());
  const rejection = assert.rejects(child.sendGenerate("exit", "held", server.baseUrl, CANARY_CLI_SECRETS.API_KEY), /CLI (closed|stdin|write)/);
  await child.terminateAndJoin();
  await rejection;
  assert.equal(child.pendingCount, 0);
  assert.equal(child.isClosed, true);
});


test("failed handshake reaps its child before spawn rejects", async (context) => {
  const directory = await mkdtemp(join(tmpdir(), "fusion-cli-handshake-"));
  context.after(() => rm(directory, { recursive: true, force: true }));
  const silentCli = join(directory, "silent.mjs");
  await writeFile(silentCli, "setInterval(() => {}, 1000);\n");
  let observedClose = false;
  await assert.rejects(AuthenticatedCliChild.spawn({
    repositoryRoot, cliPath: silentCli, loaderPath, handshakeTimeoutMs: 200,
    observeSpawn: (child) => child.once("close", () => { observedClose = true; }),
  }), /handshake timed out/);
  assert.equal(observedClose, true, "rejection must follow actual child close");
});

test("join guard reports failure only after forced child close", async (context) => {
  const child = await AuthenticatedCliChild.spawn({ repositoryRoot, cliPath, loaderPath });
  context.after(() => child.terminateAndJoin());
  assert.equal(child.child.kill("SIGSTOP"), true);
  await assert.rejects(child.join(100), /required SIGKILL; original close observed/);
  assert.equal(child.isClosed, true);
});
