import { timingSafeEqual } from "node:crypto";
import { createServer } from "node:http";

const PORT = Number(process.env.PORT || 4310);
const TOKEN = (process.env.FUSION_PREVIEW_RUNTIME_TOKEN || "").trim();
if (!TOKEN) throw new Error("FUSION_PREVIEW_RUNTIME_TOKEN is required.");

function json(response, status, value) {
  response.writeHead(status, { "content-type": "application/json", "cache-control": "no-store" });
  response.end(JSON.stringify(value));
}

function authorized(request) {
  const candidate = request.headers.authorization?.replace(/^Bearer\s+/i, "") || "";
  const left = Buffer.from(candidate);
  const right = Buffer.from(TOKEN);
  return left.length === right.length && timingSafeEqual(left, right);
}

const server = createServer((request, response) => {
  if (request.url === "/healthz") return json(response, 200, { ok: true, sessions: 0 });
  if (!authorized(request)) return json(response, 401, { error: "Unauthorized." });
  return json(response, 503, { error: "Managed previews require per-session isolation." });
});

server.listen(PORT, "0.0.0.0", () => {
  console.log(`Fusion preview worker listening on ${PORT}`);
});
