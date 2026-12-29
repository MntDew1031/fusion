import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import {
  NATIVE_RUNTIME_SECRET_ENV, NATIVE_RUNTIME_PROTOCOL, NATIVE_RUNTIME_VERSION,
  BoundedJsonLineDecoder, createAuthenticationProof, deriveSessionKey,
  createAuthenticatedRequestFrame, decodeAuthenticatedResponseFrame,
} from "../protocol";

// Use the real native CLI, from either this source tree or an explicitly selected frozen bundle.
// The fake LiteLLM-like server can see and return only top-level schema properties.
const repositoryRoot = fileURLToPath(new URL("../../../..", import.meta.url));
const cliPath = fileURLToPath(new URL("../cli.ts", import.meta.url));
const loaderPath = fileURLToPath(new URL("../../../../scripts/register-ts-test-loader.mjs", import.meta.url));
const bundlePath = process.env.FUSION_TEST_NATIVE_CLI_BUNDLE;
const grantId = "87654321-4321-4321-4321-cba987654321";
const documentId = "11111111-2222-3333-4444-555555555555";
const url = "https://example.com/heading";

type Case = {
  name: "browser_open" | "browser_tabs";
  arguments: Record<string, unknown>;
  output: Record<string, unknown>;
};

async function runNativePropertiesLoopback(fixture: Case) {
  const requests: Record<string, unknown>[] = [];
  const hostCalls: Record<string, unknown>[] = [];
  let fail: ((error: unknown) => void) | undefined;
  const server = createServer((request, response) => {
    let raw = "";
    request.setEncoding("utf8").on("data", chunk => { raw += chunk; });
    request.on("end", () => {
      try {
        assert.equal(request.url, "/v1/chat/completions");
        const body = JSON.parse(raw) as Record<string, unknown>;
        requests.push(body);
        assert(requests.length <= 5, "Native runtime repeated invalid browser calls too long");
        const tools = body.tools as { function: { name: string; parameters: Record<string, unknown> } }[];
        const offered = tools.find(tool => tool.function.name === fixture.name);
        assert(offered, `${fixture.name} was not offered to the model`);
        const properties = offered.function.parameters.properties;
        const visible = properties && typeof properties === "object" && !Array.isArray(properties)
          ? new Set(Object.keys(properties)) : new Set<string>();
        // Model behavior is deterministic: it asks for the requested action but can
        // return only arguments listed in the root properties it received.
        const transmitted = Object.fromEntries(Object.entries(fixture.arguments)
          .filter(([key]) => visible.has(key)));
        const completed = hostCalls.length === 1;
        const delta = completed
          ? { role: "assistant", content: "Browser action delivered to the native host." }
          : { role: "assistant", tool_calls: [{ index: 0, id: `properties-${requests.length}`,
              type: "function", function: { name: fixture.name, arguments: JSON.stringify(transmitted) } }] };
        response.writeHead(200, { "content-type": "text/event-stream" });
        for (const [value, finish] of [[delta, null], [{}, completed ? "stop" : "tool_calls"]] as const) {
          response.write(`data: ${JSON.stringify({ id: "properties-loopback", object: "chat.completion.chunk",
            created: 1, model: "fixture-model", choices: [{ index: 0, delta: value, finish_reason: finish }] })}\n\n`);
        }
        response.end("data: [DONE]\n\n");
      } catch (error) { fail?.(error); response.destroy(); }
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const address = server.address(); assert(address && typeof address === "object");
  const secret = randomBytes(32);
  const args = bundlePath ? [bundlePath] : ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON",
    "--experimental-strip-types", `--import=${loaderPath}`, cliPath];
  const child = spawn(process.execPath, args, { cwd: repositoryRoot,
    env: { ...process.env, [NATIVE_RUNTIME_SECRET_ENV]: secret.toString("base64url") },
    stdio: ["pipe", "pipe", "pipe"] });
  let closed = false;
  const close = new Promise<void>(resolve => child.once("close", () => { closed = true; resolve(); }));
  let stderr = "";
  child.stderr.setEncoding("utf8").on("data", chunk => { stderr += chunk; });
  let deadline: ReturnType<typeof setTimeout> | undefined;
  try {
    const decoder = new BoundedJsonLineDecoder(262144);
    let sessionKey!: Buffer;
    let sessionId = "";
    let requestSequence = 0;
    let responseSequence = 0;
    const send = (payload: Record<string, unknown>) => child.stdin.write(JSON.stringify(
      createAuthenticatedRequestFrame(sessionKey, sessionId, ++requestSequence, payload)) + "\n");
    const result = await new Promise<Record<string, unknown>>((resolve, reject) => {
      fail = reject;
      deadline = setTimeout(() => reject(new Error(`${fixture.name} native loopback timed out; ${requests.length} provider requests, ${hostCalls.length} host calls`)), 10_000);
      child.once("error", reject);
      child.once("exit", code => reject(new Error(`Native CLI exited before completion (${code}): ${stderr}`)));
      child.stdin.on("error", reject);
      child.stdout.on("data", bytes => {
        try {
          for (const line of decoder.feed(bytes)) {
            assert.equal(line.type, "line"); if (line.type !== "line") continue;
            const frame = JSON.parse(line.value);
            if (frame.type === "challenge") {
              const clientNonce = randomBytes(32).toString("base64url");
              sessionKey = deriveSessionKey(secret, frame.childNonce, clientNonce);
              child.stdin.write(JSON.stringify({ protocol: NATIVE_RUNTIME_PROTOCOL, version: NATIVE_RUNTIME_VERSION,
                type: "authenticate", requestId: `auth_${fixture.name}`, clientNonce,
                proof: createAuthenticationProof(secret, `auth_${fixture.name}`, frame.childNonce, clientNonce) }) + "\n");
              continue;
            }
            sessionId ||= frame.sessionId;
            const decoded = decodeAuthenticatedResponseFrame(sessionKey, sessionId, frame);
            assert.equal(decoded.sequence, ++responseSequence);
            const payload = decoded.payload;
            if (payload.type === "ready") {
              send({ type: "generate", requestId: `properties_${fixture.name}`,
                prompt: fixture.name === "browser_open" ? `Open ${url} in the browser.` : `Open ${url} in a new browser tab.`,
                history: [], provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model",
                  baseUrl: `http://127.0.0.1:${address.port}/v1` },
                browser: { version: 1, grantId, origin: "https://example.com", tabScoped: true, tools: [fixture.name] },
                timeoutMs: 8_000, maxOutputTokens: 256 });
            }
            if (payload.type === "tool-call") reject(new Error("Browser-only run attempted a workspace call"));
            if (payload.type === "browser-tool-call") {
              hostCalls.push(payload);
              assert.equal(payload.toolName, fixture.name);
              assert.equal(payload.grantId, grantId);
              assert.deepEqual(payload.arguments, fixture.arguments);
              send({ type: "browser-tool-result", requestId: payload.requestId, callId: payload.callId,
                grantId, success: true, output: JSON.stringify(fixture.output) });
            }
            if (payload.type === "failure") reject(new Error(`${fixture.name} native failure ${String(payload.code)} after ${requests.length} provider requests and ${hostCalls.length} host calls`));
            if (payload.type === "result") resolve(payload);
          }
        } catch (error) { reject(error); }
      });
    });
    assert.equal(result.text, "Browser action delivered to the native host.");
    assert.equal(hostCalls.length, 1, `${fixture.name} must reach native host exactly once`);
    assert.equal(requests.length, 2, "One tool request and one continuation are expected");
    assert.equal(stderr, "");
  } finally {
    clearTimeout(deadline);
    child.stdin.end();
    const terminate = setTimeout(() => { if (!closed) child.kill("SIGTERM"); }, 200);
    const kill = setTimeout(() => { if (!closed) child.kill("SIGKILL"); }, 1000);
    let closeDeadline: ReturnType<typeof setTimeout> | undefined;
    try {
      await Promise.race([close, new Promise<never>((_, reject) => {
        closeDeadline = setTimeout(() => reject(new Error("Native CLI did not close after termination")), 2_000);
      })]);
    } finally {
      clearTimeout(terminate); clearTimeout(kill); clearTimeout(closeDeadline);
      server.closeAllConnections();
      await new Promise<void>(resolve => server.close(() => resolve()));
    }
    assert(closed);
  }
}

test("native browser_open survives a properties-only LiteLLM-like loopback", { timeout: 15_000 }, async () => {
  await runNativePropertiesLoopback({ name: "browser_open", arguments: { url }, output: { status: "opened" } });
});

test("native browser_tabs new survives a properties-only LiteLLM-like loopback", { timeout: 15_000 }, async () => {
  await runNativePropertiesLoopback({ name: "browser_tabs", arguments: { documentId, action: "new", url },
    output: { status: "scheduled", documentId, inspectAgain: true,
      message: "Tab change queued after this result; new tab needs user access" } });
});
