import { createHmac, timingSafeEqual } from "node:crypto";
import { z } from "zod";

const browserRuntimeTicketSchema = z.object({
  version: z.literal(1),
  sessionId: z.string().regex(/^[a-f0-9]{64}$/),
  ownerKey: z.string().regex(/^[a-f0-9]{64}$/),
  purpose: z.literal("human-mcp").optional(),
  issuedAt: z.number().int().positive(),
  expiresAt: z.number().int().positive(),
});

export type BrowserRuntimeTicket = z.infer<typeof browserRuntimeTicketSchema>;

const DEFAULT_TICKET_TTL_MS = 15 * 60_000;
const MAX_TICKET_TTL_MS = 30 * 60_000;
const MAX_CLOCK_SKEW_MS = 30_000;

function browserRuntimeSecret() {
  const secret = process.env.FUSION_BROWSER_RUNTIME_SECRET?.trim() ?? "";
  if (secret.length < 32) {
    throw new Error("FUSION_BROWSER_RUNTIME_SECRET must contain at least 32 characters.");
  }
  return secret;
}

function signature(payload: string, secret = browserRuntimeSecret()) {
  return createHmac("sha256", secret).update(payload).digest("base64url");
}

export function signBrowserRuntimeTicket(
  input: Pick<BrowserRuntimeTicket, "sessionId" | "ownerKey" | "purpose">,
  now = Date.now(),
  ttlMs = DEFAULT_TICKET_TTL_MS,
) {
  const boundedTtl = Math.max(1_000, Math.min(MAX_TICKET_TTL_MS, Math.floor(ttlMs)));
  const ticket = browserRuntimeTicketSchema.parse({
    version: 1,
    ...input,
    issuedAt: now,
    expiresAt: now + boundedTtl,
  });
  const payload = Buffer.from(JSON.stringify(ticket)).toString("base64url");
  return `${payload}.${signature(payload)}`;
}

export function verifyBrowserRuntimeTicket(token: string, now = Date.now()): BrowserRuntimeTicket {
  const [payload, suppliedSignature, extra] = token.split(".");
  if (!payload || !suppliedSignature || extra) throw new Error("The browser runtime ticket is invalid.");
  const expectedSignature = signature(payload);
  const supplied = Buffer.from(suppliedSignature);
  const expected = Buffer.from(expectedSignature);
  if (supplied.length !== expected.length || !timingSafeEqual(supplied, expected)) {
    throw new Error("The browser runtime ticket signature is invalid.");
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(Buffer.from(payload, "base64url").toString("utf8"));
  } catch {
    throw new Error("The browser runtime ticket payload is invalid.");
  }
  const ticket = browserRuntimeTicketSchema.parse(parsed);
  if (ticket.issuedAt > now + MAX_CLOCK_SKEW_MS) throw new Error("The browser runtime ticket is not active yet.");
  if (ticket.expiresAt <= now) throw new Error("The browser runtime ticket has expired.");
  if (ticket.expiresAt - ticket.issuedAt > MAX_TICKET_TTL_MS) {
    throw new Error("The browser runtime ticket lifetime is invalid.");
  }
  return ticket;
}
