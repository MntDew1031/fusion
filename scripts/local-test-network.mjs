import { createServer } from "node:http";
import { appendFileSync, writeSync } from "node:fs";
import { Socket } from "node:net";

export const fixtureModel = "fusion-fixture-model";

export async function startBrowserTestProxy(onDenied) {
  const server = createServer((request, response) => {
    onDenied("Blocked browser request to " + new URL(request.url, "http://127.0.0.1").origin);
    response.writeHead(403).end();
  });
  server.on("connect", (request, socket) => {
    onDenied("Blocked browser tunnel to " + request.url);
    socket.end("HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n");
  });
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  return {
    options: (...origins) => ({
      server: "http://127.0.0.1:" + server.address().port,
      bypass: "<-loopback>," + origins.map((origin) => new URL(origin).host).join(","),
    }),
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

export function stopOnTestNetworkViolation(message) {
  const report = `Fusion test network guard: ${message}\n`;
  writeSync(2, report);
  try {
    if (process.env.FUSION_TEST_NETWORK_REPORT) appendFileSync(process.env.FUSION_TEST_NETWORK_REPORT, report);
  } finally {
    process.exit(1);
  }
}

export function installLocalTestNetworkGuard(ports, onDenied = stopOnTestNetworkViolation) {
  const allowed = new Set(ports.map(Number));
  const connect = Socket.prototype.connect;
  Socket.prototype.connect = function (...args) {
    const [target, host] = Array.isArray(args[0]) ? args[0] : args;
    const options = target && typeof target === "object" ? target : { port: target, host };
    const address = options.host ?? "localhost";
    const port = Number(options.port);
    if (!["127.0.0.1", "::1", "localhost"].includes(address) || !allowed.has(port)) {
      const message = `Blocked outbound TCP connection to ${address}:${port} before connecting.`;
      onDenied(message);
      throw new Error(message);
    }
    return connect.apply(this, args);
  };
  return () => { Socket.prototype.connect = connect; };
}

export async function startModelStatusFixture(onDenied = stopOnTestNetworkViolation, streamChat = false, catalog = false) {
  const server = createServer(async (request, response) => {
    if (streamChat && request.method === "POST" && request.url === "/v1/chat/completions") {
      if (catalog) {
        let body = "";
        for await (const chunk of request) body += chunk;
        const payload = JSON.parse(body);
        if (payload.model === "fixture-text-only" && payload.tools?.length) {
          onDenied("A text-only fixture model received tool definitions.");
          response.writeHead(400).end();
          return;
        }
      } else {
        request.resume();
      }
      response.writeHead(200, { "Content-Type": "text/event-stream" });
      const chunk = (delta, finish_reason = null) => response.write(`data: ${JSON.stringify({
        id: "chatcmpl-fixture", model: fixtureModel, choices: [{ index: 0, delta, finish_reason }],
      })}\n\n`);
      chunk({ role: "assistant", reasoning_content: "Fixture reasoning for the saved reply." });
      chunk({ content: "The fixture reply." });
      chunk({}, "stop");
      response.end("data: [DONE]\n\n");
      return;
    }
    if (streamChat && request.method === "GET" && request.url === "/v1/model/info") {
      response.writeHead(200, { "Content-Type": "application/json" });
      response.end(JSON.stringify({ data: [
        { model_name: fixtureModel, model_info: {
          display_name: "Fixture Reasoning", max_input_tokens: 131_072, max_output_tokens: 4_096,
          supports_reasoning: true, supports_function_calling: true, supports_vision: true,
        } },
        ...(catalog ? [{ model_name: "fixture-text-only", model_info: {
          display_name: "Fixture Text Only", max_input_tokens: 16_384, max_output_tokens: 2_048,
          supports_reasoning: false, supports_function_calling: false, supports_vision: false,
        } }] : []),
      ] }));
      return;
    }
    if (request.method !== "GET" || request.url !== "/v1/models") {
      onDenied("Unexpected model fixture route.");
      response.writeHead(405).end();
      return;
    }
    response.writeHead(200, { "Content-Type": "application/json", "Cache-Control": "no-store" });
    response.end(JSON.stringify({ data: [
      { id: fixtureModel },
      ...(catalog ? [{ id: "fixture-text-only" }, { id: "fixture-unknown" }] : []),
    ] }));
  });
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  const { port } = server.address();
  return {
    port,
    close: () => new Promise((resolve, reject) => server.close((error) => error ? reject(error) : resolve())),
  };
}
