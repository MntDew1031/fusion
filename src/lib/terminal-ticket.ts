import { createHmac, timingSafeEqual } from "node:crypto";
import { z } from "zod";
import { currentKeyringSigningKey } from "@/lib/encryption-keyring";
import { MOUNTED_EXECUTION_UNAVAILABLE } from "@/lib/terminal-policy";
import { workspaceRootSchema } from "@/lib/workspace-root";

const ticketPayloadSchema = z.object({
  version: z.literal(1),
  ownerId: z.string().min(1).max(80),
  connectionId: z.string().min(1).max(80),
  workspaceRoot: workspaceRootSchema.default("."),
  expiresAt: z.number().int().positive(),
  nonce: z.string().regex(/^[a-f0-9]{32}$/),
});

export type TerminalTicketPayload = z.infer<typeof ticketPayloadSchema>;
type TerminalTicketInput = z.input<typeof ticketPayloadSchema>;

function signature(encodedPayload: string) {
  return createHmac("sha256", currentKeyringSigningKey("terminal-ticket")).update("fusion/terminal-ticket/v1\0").update(encodedPayload).digest("base64url");
}

export function issueTerminalTicket(payload: TerminalTicketInput) {
  const parsed = ticketPayloadSchema.parse(payload);
  if (parsed.connectionId === "mounted") throw new Error(MOUNTED_EXECUTION_UNAVAILABLE);
  const encodedPayload = Buffer.from(JSON.stringify(parsed)).toString("base64url");
  return `${encodedPayload}.${signature(encodedPayload)}`;
}

export function verifyTerminalTicket(ticket: string, now = Date.now()) {
  const [encodedPayload, providedSignature, extra] = ticket.split(".");
  if (!encodedPayload || !providedSignature || extra) throw new Error("The terminal session ticket is invalid.");
  const expected = Buffer.from(signature(encodedPayload));
  const provided = Buffer.from(providedSignature);
  if (expected.length !== provided.length || !timingSafeEqual(expected, provided)) {
    throw new Error("The terminal session ticket is invalid.");
  }
  let decoded: unknown;
  try { decoded = JSON.parse(Buffer.from(encodedPayload, "base64url").toString("utf8")); }
  catch { throw new Error("The terminal session ticket is invalid."); }
  const payload = ticketPayloadSchema.parse(decoded);
  if (payload.connectionId === "mounted") throw new Error(MOUNTED_EXECUTION_UNAVAILABLE);
  if (payload.expiresAt <= now || payload.expiresAt > now + 90_000) {
    throw new Error("The terminal session ticket expired.");
  }
  return payload;
}
