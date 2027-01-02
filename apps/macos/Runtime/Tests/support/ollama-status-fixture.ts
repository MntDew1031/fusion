import assert from "node:assert/strict";
import type { IncomingMessage, ServerResponse } from "node:http";

/** These compatibility fixtures serve inference, with no Ollama status route. */
export function omitOllamaStatusRoute(request: IncomingMessage, response: ServerResponse, path = "/api/ps"): boolean {
  if (request.method !== "GET" || request.url !== path) return false;
  assert.ok(request.headers["content-length"] === undefined || request.headers["content-length"] === "0");
  assert.equal(request.headers["transfer-encoding"], undefined, "status read must not carry a prompt");
  request.resume();
  response.writeHead(404);
  response.end();
  return true;
}
