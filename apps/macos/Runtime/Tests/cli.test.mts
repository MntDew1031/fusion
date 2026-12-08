import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import { NATIVE_RUNTIME_SECRET_ENV, NATIVE_RUNTIME_PROTOCOL, NATIVE_RUNTIME_VERSION, BoundedJsonLineDecoder, createAuthenticationProof, deriveSessionKey, createAuthenticatedRequestFrame, decodeAuthenticatedResponseFrame } from "../protocol";

const repositoryRoot = fileURLToPath(new URL("../../../..", import.meta.url));
const cliPath = fileURLToPath(new URL("../cli.ts", import.meta.url));
const loaderPath = fileURLToPath(new URL("../../../../scripts/register-ts-test-loader.mjs", import.meta.url));

function runCli(value: string | undefined) {
  return new Promise<{ code: number | null; stdout: string; stderr: string }>((resolve, reject) => {
    const environment = { ...process.env };
    delete environment[NATIVE_RUNTIME_SECRET_ENV];
    if (value !== undefined) environment[NATIVE_RUNTIME_SECRET_ENV] = value;
    const child = spawn(process.execPath, [
      "--disable-warning=MODULE_TYPELESS_PACKAGE_JSON",
      "--experimental-strip-types",
      `--import=${loaderPath}`,
      cliPath,
    ], {
      cwd: repositoryRoot,
      env: environment,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.setEncoding("utf8").on("data", (chunk) => { stdout += chunk; });
    child.stderr.setEncoding("utf8").on("data", (chunk) => { stderr += chunk; });
    child.once("error", reject);
    child.once("exit", (code) => resolve({ code, stdout, stderr }));
  });
}

test("CLI fails closed when its bootstrap secret is missing", async () => {
  const result = await runCli(undefined);
  assert.equal(result.code, 78);
  assert.equal(result.stdout, "");
  assert.equal(result.stderr, "Fusion native runtime authentication is unavailable.\n");
});

test("CLI rejects malformed bootstrap material without reflecting it", async () => {
  const invalidSecret = `invalid-${randomBytes(16).toString("hex")}`;
  const result = await runCli(invalidSecret);
  assert.equal(result.code, 78);
  assert.equal(result.stdout, "");
  assert.equal(result.stderr, "Fusion native runtime authentication is unavailable.\n");
  assert.equal(result.stderr.includes(invalidSecret), false);
});

test("actual child CLI carries an authenticated host tool result into the next model step", async (context) => {
  const bodies: Record<string, unknown>[] = [];
  const server = createServer((request, response) => {
    let body = ""; request.setEncoding("utf8").on("data", (chunk) => { body += chunk; });
    request.on("end", () => {
      bodies.push(JSON.parse(body));
      response.writeHead(200, { "content-type": "text/event-stream" });
      const first = bodies.length === 1;
      const delta = first ? { role: "assistant", tool_calls: [{ index: 0, id: "provider-id", type: "function", function: { name: "readFile", arguments: '{"path":"test.yaml"}' } }] }
        : { role: "assistant", content: "The project file says port 8080." };
      for (const [value, finish] of [[delta, null], [{}, first ? "tool_calls" : "stop"]]) {
        response.write(`data: ${JSON.stringify({ id: "fixture", object: "chat.completion.chunk", created: 1, model: "fixture-model", choices: [{ index: 0, delta: value, finish_reason: finish }] })}\n\n`);
      }
      response.end("data: [DONE]\n\n");
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>((resolve) => server.close(() => resolve())));
  const address = server.address(); assert(address && typeof address === "object");
  const secret = randomBytes(32);
  const child = spawn(process.execPath, ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types", `--import=${loaderPath}`, cliPath], {
    cwd: repositoryRoot, env: { ...process.env, [NATIVE_RUNTIME_SECRET_ENV]: secret.toString("base64url") }, stdio: ["pipe", "pipe", "pipe"],
  });
  context.after(() => { child.kill(); });
  const decoder = new BoundedJsonLineDecoder(262144);
  let sessionKey: Buffer;
  let sessionId = "";
  let sequence = 0;
  let toolCount = 0;
  let stderr = "";
  child.stderr.setEncoding("utf8").on("data", (chunk) => { stderr += chunk; });
  const send = (payload: Record<string, unknown>) => child.stdin.write(JSON.stringify(createAuthenticatedRequestFrame(sessionKey, sessionId, ++sequence, payload)) + "\n");
  const result = await new Promise<Record<string, unknown>>((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("CLI workspace test timed out.")), 10000);
    context.after(() => clearTimeout(timer));
    child.once("error", reject);
    child.stdout.on("data", (bytes) => {
      try {
        for (const line of decoder.feed(bytes)) {
          assert.equal(line.type, "line"); if (line.type !== "line") continue;
          const frame = JSON.parse(line.value);
          if (frame.type === "challenge") {
            const clientNonce = randomBytes(32).toString("base64url");
            sessionKey = deriveSessionKey(secret, frame.childNonce, clientNonce);
            child.stdin.write(JSON.stringify({ protocol: NATIVE_RUNTIME_PROTOCOL, version: NATIVE_RUNTIME_VERSION, type: "authenticate", requestId: "auth_cli", clientNonce,
              proof: createAuthenticationProof(secret, "auth_cli", frame.childNonce, clientNonce) }) + "\n");
          } else {
            sessionId ||= frame.sessionId;
            const { payload } = decodeAuthenticatedResponseFrame(sessionKey, sessionId, frame);
            if (payload.type === "ready") send({ type: "generate", requestId: "cli_workspace", prompt: "Read test.yaml", history: [],
              provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model", baseUrl: `http://127.0.0.1:${address.port}/v1` },
              workspace: { version: 1, grantId: "12345678-1234-1234-1234-123456789abc", tools: ["readFile"] } });
            if (payload.type === "tool-call") {
              toolCount++;
              assert.equal(payload.toolName, "readFile"); assert.deepEqual(payload.arguments, { path: "test.yaml" });
              send({ type: "tool-result", requestId: payload.requestId, callId: payload.callId, grantId: payload.grantId, success: true, output: JSON.stringify({ path: "test.yaml", text: "port: 8080", byteCount: 10, sha256: "a".repeat(64) }) });
            }
            if (payload.type === "failure") reject(new Error(JSON.stringify(payload)));
            if (payload.type === "result") { clearTimeout(timer); resolve(payload); }
          }
        }
      } catch (error) { reject(error); }
    });
  });
  assert.equal(result.text, "The project file says port 8080.");
  assert.equal(toolCount, 1); assert.equal(bodies.length, 2);
  assert.match(JSON.stringify(bodies[1].messages), /port: 8080/);
  assert.equal(stderr, "");
  child.stdin.end();
});
