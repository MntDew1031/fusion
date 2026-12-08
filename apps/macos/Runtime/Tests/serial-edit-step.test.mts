import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import type { GenerateRequest } from "../protocol";

for (const outcome of ["declined", "stale", "different-edits", "mixed", "malformed", "cancelled"] as const) {
  test(`one model step settles each edit review in provider order (${outcome})`, async context => {
    const paths = ["alpha.txt", "beta.txt", "gamma.txt"];
    const toolNames = outcome === "different-edits" ? ["createFile", "replaceFile", "editFile"] : ["createFile", "createFile", "createFile"];
    const expectedHash = "a".repeat(64);
    const argumentsFor = (path: string, index: number) => {
      if (outcome === "mixed" && index === 1) return { path };
      if (toolNames[index] === "replaceFile") return { path, expectedHash, text: "fixture\n" };
      if (toolNames[index] === "editFile") return { path, expectedHash, oldText: "before", newText: "after" };
      return { path, text: outcome === "malformed" && index === 1 ? 42 : "fixture\n" };
    };
    const messages: { role: string; tool_call_id?: string; content?: string }[][] = [];
    const server = createServer((request, response) => {
      let body = "";
      request.setEncoding("utf8");
      request.on("data", text => { body += text; });
      request.on("end", () => {
        messages.push(JSON.parse(body).messages);
        const first = messages.length === 1;
        const delta = first ? { tool_calls: paths.map((path, index) => ({
          index, id: `fixture-${index}`, type: "function",
          function: {
            name: outcome === "mixed" && index === 1 ? "readFile" : toolNames[index],
            arguments: JSON.stringify(argumentsFor(path, index)),
          },
        })) } : { content: "The fixture reviews finished." };
        const chunk = (value: unknown, finish_reason: string | null) => `data: ${JSON.stringify({
          id: "serial-edits-fixture", object: "chat.completion.chunk", created: 1,
          model: "fixture-model", choices: [{ index: 0, delta: value, finish_reason }],
        })}\n\n`;
        response.writeHead(200, { "content-type": "text/event-stream" });
        response.write(chunk(delta, null));
        response.write(chunk({}, first ? "tool_calls" : "stop"));
        response.end("data: [DONE]\n\n");
      });
    });
    await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
    context.after(() => { server.closeAllConnections(); server.close(); });
    const address = server.address();
    assert(address && typeof address === "object");
    const request: GenerateRequest = {
      type: "generate", requestId: `serial-edits-${outcome}`, history: [],
      prompt: "Propose creation of three fixture files.",
      provider: { kind: "litellm", providerId: "fixture", modelId: "fixture-model",
        baseUrl: `http://127.0.0.1:${address.port}/v1` },
      timeoutMs: 5000, maxOutputTokens: 2048,
      workspace: { version: 1, grantId: "12345678-1234-1234-1234-123456789abc", tools: ["createFile", "replaceFile", "editFile", "readFile"] },
    };
    const events: string[] = [];
    const cancel = new AbortController();
    const signal = AbortSignal.any([cancel.signal, AbortSignal.timeout(5000)]);
    const refused = { success: false, output: outcome === "stale" ? "File changed. No write was performed." : "Declined. No write was performed." };
    const applied = { success: true, output: "Applied fixture file." };
    let active = 0;
    const run = generateNativeLocalResponse(request, signal, async () => {}, async call => {
      assert.equal(active++, 0, "the previous review must finish before another starts");
      const path = call.arguments.path;
      if (outcome === "different-edits") {
        const index = paths.indexOf(path);
        assert.equal(call.toolName, toolNames[index]);
        assert.deepEqual(call.arguments, argumentsFor(path, index));
      }
      events.push(`review:${path}`);
      await new Promise(resolve => setTimeout(resolve, 10));
      if (outcome === "cancelled") cancel.abort(new Error("Fixture cancelled review."));
      active--;
      events.push(`result:${path}`);
      return path === paths[0] ? refused : applied;
    });
    if (outcome === "mixed" || outcome === "malformed") {
      await assert.rejects(run);
      assert.deepEqual(events, [], "no member of an invalid step reaches review");
      assert.equal(messages.length, 1);
    } else if (outcome === "cancelled") {
      await assert.rejects(run);
      assert.deepEqual(events, ["review:alpha.txt", "result:alpha.txt"]);
      assert.equal(messages.length, 1);
    } else {
      assert.equal((await run).text, "The fixture reviews finished.");
      assert.deepEqual(events, paths.flatMap(path => [`review:${path}`, `result:${path}`]));
      assert.equal(messages.length, 2);
      const receipts = messages[1].filter(message => message.role === "tool");
      assert.deepEqual(receipts.map(message => message.tool_call_id), ["fixture-0", "fixture-1", "fixture-2"]);
      assert.deepEqual(receipts.map(message => JSON.parse(message.content ?? "")), [refused, applied, applied]);
    }
  });
}
