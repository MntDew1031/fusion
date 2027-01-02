import { omitOllamaStatusRoute } from "./support/ollama-status-fixture.ts";
import assert from "node:assert/strict";
import { createServer, type ServerResponse } from "node:http";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { AuthenticatedCliChild } from "./support/cli-endurance";

const repositoryRoot = fileURLToPath(new URL("../../../..", import.meta.url));
const cliPath = process.env.FUSION_TEST_NATIVE_CLI_BUNDLE ?? fileURLToPath(new URL("../cli.ts", import.meta.url));
const loaderPath = fileURLToPath(new URL("../../../../scripts/register-ts-test-loader.mjs", import.meta.url));

for (const kind of ["ollama", "llamacpp", "litellm"] as const) {
  test(`two native CLI children overlap on the same ${kind} connection`, { timeout: 20_000 }, async context => {
    const requests = new Map<string, ServerResponse>();
    let posts = 0;
    const server = createServer((request, response) => {
      if (omitOllamaStatusRoute(request, response)) return;
      assert.equal(request.method, "POST");
      assert.ok(["/v1/chat/completions", "/api/chat"].includes(request.url ?? ""), String(request.url));
      let body = "";
      request.setEncoding("utf8");
      request.on("data", part => { body += part; });
      request.on("end", () => {
        const { messages } = JSON.parse(body);
        const input = messages.at(-1).content;
        assert(input === "chat A" || input === "chat B");
        assert(!requests.has(input), "Each chat sends only one POST");
        posts++;
        requests.set(input, response);
        if (requests.size !== 2) return;
        for (const [prompt, output] of requests) {
          const chunk = (delta: object, finishReason: string | null) => "data: " + JSON.stringify({
            id: prompt, object: "chat.completion.chunk", created: 1, model: "fixture-model",
            choices: [{ index: 0, delta, finish_reason: finishReason }],
          }) + "\n\n";
          output.writeHead(200, { "content-type": "text/event-stream" });
          output.end(chunk({ content: `answer for ${prompt}` }, null) + chunk({}, "stop") + "data: [DONE]\n\n");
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
    const endpoint = `http://127.0.0.1:${address.port}/v1`;

    async function startChild() {
      const child = await AuthenticatedCliChild.spawn({ repositoryRoot, cliPath, loaderPath });
      context.after(() => child.terminateAndJoin());
      return child;
    }

    const [first, second] = await Promise.all([startChild(), startChild()]);
    const [a, b] = await Promise.all([
      first.sendGenerate("first", "chat A", endpoint, "synthetic-key", 8_000, kind),
      second.sendGenerate("second", "chat B", endpoint, "synthetic-key", 8_000, kind),
    ]);
    assert.equal(posts, 2);
    assert.equal(a.terminal.type, "result");
    assert.equal(b.terminal.type, "result");
    assert.equal(a.text, "answer for chat A");
    assert.equal(b.text, "answer for chat B");
    for (const exit of await Promise.all([first.join(), second.join()])) {
      assert.equal(exit.code, 0);
      assert.equal(exit.stderr, "");
    }
  });
}
