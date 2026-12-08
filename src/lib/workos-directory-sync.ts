import "server-only";

import { createHmac, timingSafeEqual } from "node:crypto";
import { z } from "zod";

/**
 * WorkOS Directory Sync receiver (0.17, "where licensed").
 *
 * Directory Sync is a licensed WorkOS feature. Fusion's side of the integration
 * is this receiver: verify the signature, then map directory events onto the
 * existing membership store. Without a license no events arrive and nothing
 * here runs, which is why it is written to fail closed rather than to assume a
 * webhook is genuine.
 *
 * Verification is the whole security boundary — this endpoint mutates who can
 * access the deployment — so an unsigned, misconfigured, stale, or tampered
 * request is rejected before its body is interpreted.
 */

export class DirectorySyncError extends Error {
  readonly status: number;
  constructor(message: string, status: number) {
    super(message);
    this.status = status;
  }
}

/** Rejects replays of a captured request. WorkOS recommends five minutes. */
const DEFAULT_TOLERANCE_SECONDS = 300;

export const directoryEventSchema = z.object({
  id: z.string().trim().min(1).max(200),
  event: z.enum([
    "dsync.user.created",
    "dsync.user.updated",
    "dsync.user.deleted",
    "dsync.group.user_added",
    "dsync.group.user_removed",
  ]),
  data: z.object({
    id: z.string().trim().min(1).max(200).optional(),
    email: z.string().trim().email().max(320).optional(),
    emails: z.array(z.object({ value: z.string().trim().email().max(320), primary: z.boolean().optional() })).optional(),
    state: z.enum(["active", "inactive", "suspended"]).optional(),
    idp_id: z.string().trim().max(200).optional(),
    group: z.object({ name: z.string().trim().max(200) }).optional(),
  }),
});
export type DirectoryEvent = z.infer<typeof directoryEventSchema>;

export function parseDirectoryEventBody(rawBody: string): DirectoryEvent {
  let payload: unknown;
  try {
    payload = JSON.parse(rawBody) as unknown;
  } catch {
    throw new DirectorySyncError("Directory event payload is not valid JSON.", 400);
  }

  const parsed = directoryEventSchema.safeParse(payload);
  if (!parsed.success) throw new DirectorySyncError("Unrecognized directory event.", 400);
  return parsed.data;
}

export function directorySyncConfigured(environment: NodeJS.ProcessEnv = process.env) {
  return Boolean(environment.WORKOS_WEBHOOK_SECRET?.trim());
}

/**
 * Verifies a `WorkOS-Signature: t=<unix>, v1=<hex>` header. The signed payload
 * is `<timestamp>.<raw body>`, so the raw bytes must be passed in exactly as
 * received — re-serializing parsed JSON would change them and fail verification
 * for legitimate requests.
 */
export function verifyDirectorySignature(
  rawBody: string,
  signatureHeader: string | null,
  options: { environment?: NodeJS.ProcessEnv; now?: Date; toleranceSeconds?: number } = {},
) {
  const environment = options.environment ?? process.env;
  const secret = environment.WORKOS_WEBHOOK_SECRET?.trim();
  if (!secret) throw new DirectorySyncError("Directory Sync is not configured for this deployment.", 503);
  if (!signatureHeader) throw new DirectorySyncError("Missing webhook signature.", 401);

  const parts = Object.fromEntries(
    signatureHeader.split(",").map((entry) => {
      const separator = entry.indexOf("=");
      return separator < 1 ? ["", ""] : [entry.slice(0, separator).trim(), entry.slice(separator + 1).trim()];
    }),
  );
  const timestamp = Number(parts.t);
  const provided = parts.v1;
  if (!Number.isFinite(timestamp) || !provided) throw new DirectorySyncError("Malformed webhook signature.", 401);

  const ageSeconds = Math.abs((options.now?.getTime() ?? Date.now()) - timestamp) / 1000;
  const tolerance = options.toleranceSeconds ?? DEFAULT_TOLERANCE_SECONDS;
  if (ageSeconds > tolerance) throw new DirectorySyncError("Webhook signature is outside the accepted time window.", 401);

  const expected = createHmac("sha256", secret).update(`${timestamp}.${rawBody}`, "utf8").digest("hex");
  const expectedBuffer = Buffer.from(expected, "utf8");
  const providedBuffer = Buffer.from(provided, "utf8");
  // Compare in constant time, and only after a length check, since
  // timingSafeEqual throws on a length mismatch.
  if (expectedBuffer.length !== providedBuffer.length || !timingSafeEqual(expectedBuffer, providedBuffer)) {
    throw new DirectorySyncError("Webhook signature does not match.", 401);
  }
  return true;
}

function primaryEmail(event: DirectoryEvent) {
  if (event.data.email) return event.data.email.toLowerCase();
  const emails = event.data.emails ?? [];
  const chosen = emails.find((entry) => entry.primary) ?? emails[0];
  return chosen?.value.toLowerCase() ?? null;
}

export type DirectoryAction =
  | { kind: "invite"; email: string; role: "admin" | "member" | "viewer" }
  | { kind: "suspend"; email: string }
  | { kind: "reinstate"; email: string }
  | { kind: "ignore"; reason: string };

/**
 * Maps a directory event to the membership change it implies.
 *
 * Deliberately conservative: a directory removal *suspends* rather than
 * deletes, so revoking access never destroys the audit trail or a record an
 * administrator may need. Deletion stays a human decision.
 */
export function directoryActionFor(
  event: DirectoryEvent,
  options: { adminGroup?: string; viewerGroup?: string } = {},
): DirectoryAction {
  const email = primaryEmail(event);
  if (!email) return { kind: "ignore", reason: "Event carries no usable email address." };

  switch (event.event) {
    case "dsync.user.created":
      return { kind: "invite", email, role: "member" };
    case "dsync.user.deleted":
      return { kind: "suspend", email };
    case "dsync.user.updated":
      return event.data.state === "active" ? { kind: "reinstate", email } : { kind: "suspend", email };
    case "dsync.group.user_added": {
      const group = event.data.group?.name;
      if (options.adminGroup && group === options.adminGroup) return { kind: "invite", email, role: "admin" };
      if (options.viewerGroup && group === options.viewerGroup) return { kind: "invite", email, role: "viewer" };
      return { kind: "invite", email, role: "member" };
    }
    case "dsync.group.user_removed":
      // Losing one group does not necessarily mean losing access, so this is
      // reported rather than acted on.
      return { kind: "ignore", reason: "Group removal does not by itself revoke Fusion access." };
    default:
      return { kind: "ignore", reason: "Unhandled directory event." };
  }
}
