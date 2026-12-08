export class RequestSafetyError extends Error {
  readonly status: number;

  constructor(
    message: string,
    status: number,
  ) {
    super(message);
    this.status = status;
  }
}

function configuredPublicOrigin() {
  const value = process.env.FUSION_PUBLIC_URL;
  if (!value) return undefined;
  try {
    return new URL(value).origin;
  } catch {
    return undefined;
  }
}

/**
 * The origin the browser actually addressed, derived from the request headers.
 *
 * `new URL(request.url).origin` cannot be used alone: Next.js in standalone
 * mode reconstructs the URL as `localhost` regardless of the interface it is
 * served on, so a deployment reached by IP or LAN hostname — the documented
 * example-nas `http://example-nas-IP:3000` and k3s NodePort flows — saw every
 * state-changing request rejected as cross-origin.
 *
 * Comparing Origin against Host is the standard CSRF check and stays safe: a
 * browser sets Host to the site it is contacting and Origin to the site that
 * initiated the request, so a page on another origin produces a mismatch. An
 * attacker cannot forge either header from script.
 */
function requestedOrigins(request: Request) {
  const forwardedHost = request.headers.get("x-forwarded-host");
  const host = forwardedHost ?? request.headers.get("host");
  if (!host) return [];
  // Behind the gateway the external scheme is https while the hop is http.
  const forwardedProto = request.headers.get("x-forwarded-proto")?.split(",")[0]?.trim();
  const schemes = forwardedProto ? [forwardedProto] : ["http", "https"];
  return schemes.map((scheme) => `${scheme}://${host}`);
}

export function enforceSameOrigin(request: Request) {
  const origin = request.headers.get("origin");
  if (!origin) return;

  const allowed = new Set<string | undefined>([
    new URL(request.url).origin,
    configuredPublicOrigin(),
    ...requestedOrigins(request),
  ]);
  allowed.delete(undefined);

  if (!allowed.has(origin)) {
    throw new RequestSafetyError("Cross-origin state changes are not allowed.", 403);
  }
}

export async function readBoundedJson(
  request: Request,
  maxBytes = 5_000_000,
): Promise<unknown> {
  enforceSameOrigin(request);

  const contentType = request.headers.get("content-type") ?? "";
  if (!contentType.toLowerCase().includes("application/json")) {
    throw new RequestSafetyError("Content-Type must be application/json.", 415);
  }

  const declaredLength = Number(request.headers.get("content-length"));
  if (Number.isFinite(declaredLength) && declaredLength > maxBytes) {
    throw new RequestSafetyError("Request body is too large.", 413);
  }

  const body = await request.text();
  if (new TextEncoder().encode(body).byteLength > maxBytes) {
    throw new RequestSafetyError("Request body is too large.", 413);
  }

  try {
    return JSON.parse(body) as unknown;
  } catch {
    throw new RequestSafetyError("Request body is not valid JSON.", 400);
  }
}

export async function readBoundedBody(
  request: Request,
  maxBytes = 5_000_000,
): Promise<Uint8Array> {
  enforceSameOrigin(request);

  const declaredLength = Number(request.headers.get("content-length"));
  if (Number.isFinite(declaredLength) && declaredLength > maxBytes) {
    throw new RequestSafetyError("Request body is too large.", 413);
  }

  const reader = request.body?.getReader();
  if (!reader) return new Uint8Array();
  const chunks: Uint8Array[] = [];
  let total = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > maxBytes) {
      await reader.cancel().catch(() => undefined);
      throw new RequestSafetyError("Request body is too large.", 413);
    }
    chunks.push(value);
  }

  const body = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    body.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return body;
}

export function safetyErrorResponse(error: unknown) {
  if (!(error instanceof RequestSafetyError)) return undefined;
  return Response.json(
    { error: error.message },
    {
      status: error.status,
      headers: { "Cache-Control": "no-store" },
    },
  );
}

export function validateChatMessages(messages: unknown[]) {
  let partCount = 0;

  for (const message of messages) {
    if (!message || typeof message !== "object") {
      throw new RequestSafetyError("Chat messages must be structured objects.", 400);
    }

    const parts = "parts" in message ? message.parts : undefined;
    if (!Array.isArray(parts)) continue;
    partCount += parts.length;
    if (partCount > 200) {
      throw new RequestSafetyError("Chat request contains too many message parts.", 400);
    }

    for (const part of parts) {
      if (!part || typeof part !== "object" || !("type" in part)) continue;
      const type = String(part.type).toLowerCase();
      if (type === "image" || type.startsWith("image-")) {
        throw new RequestSafetyError("Legacy image message parts are not supported. Attach the image as a file.", 400);
      }
    }
  }
}
