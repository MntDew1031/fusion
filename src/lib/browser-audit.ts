import "server-only";

import { createHash, randomUUID } from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import { decryptWithKeyring, encryptWithKeyring } from "@/lib/encryption-keyring";

const DEFAULT_RETENTION_DAYS = 30;
const DEFAULT_MAX_EVENTS_PER_OWNER = 500;

const actorSchema = z.enum(["agent", "user"]);
const statusSchema = z.enum(["success", "failure", "blocked"]);
const auditEventSchema = z.object({
  id: z.string().regex(/^browser_[A-Za-z0-9-]{20,64}$/),
  threadId: z.string().trim().min(1).max(320),
  workspaceKey: z.string().trim().min(1).max(320),
  actor: actorSchema,
  action: z.string().trim().min(1).max(80),
  label: z.string().trim().min(1).max(180),
  status: statusSchema,
  location: z.string().trim().min(1).max(1_024).nullable(),
  durationMs: z.number().int().nonnegative().max(300_000),
  createdAt: z.string().datetime(),
});
const ledgerSchema = z.object({
  version: z.literal(1),
  ownerId: z.string().min(1).max(320),
  events: z.array(auditEventSchema),
});

export type BrowserAuditActor = z.infer<typeof actorSchema>;
export type BrowserAuditStatus = z.infer<typeof statusSchema>;
export type BrowserAuditEvent = z.infer<typeof auditEventSchema>;
export type BrowserAuditInput = Omit<BrowserAuditEvent, "id" | "createdAt"> & { createdAt?: string };

let mutationTail = Promise.resolve();

function boundedIntegerEnvironment(name: string, fallback: number, minimum: number, maximum: number) {
  const raw = process.env[name]?.trim() ?? "";
  if (!/^\d+$/.test(raw)) return fallback;
  return Math.max(minimum, Math.min(maximum, Number.parseInt(raw, 10)));
}

export function browserAuditLimits() {
  return {
    retentionDays: boundedIntegerEnvironment("FUSION_BROWSER_AUDIT_RETENTION_DAYS", DEFAULT_RETENTION_DAYS, 1, 90),
    maxEventsPerOwner: boundedIntegerEnvironment("FUSION_BROWSER_AUDIT_MAX_EVENTS_PER_OWNER", DEFAULT_MAX_EVENTS_PER_OWNER, 10, 2_000),
  };
}

function rootPath() {
  return path.resolve(
    /* turbopackIgnore: true */
    process.env.FUSION_BROWSER_AUDIT_DATA_ROOT ?? (
      process.env.NODE_ENV === "production"
        ? "/data/browser-audit"
        : path.join(process.cwd(), ".fusion-data/browser-audit")
    ),
  );
}

function ownerPath(ownerId: string) {
  const digest = createHash("sha256").update(ownerId).digest("hex");
  return path.join(rootPath(), "owners", `${digest}.json`);
}

function encrypt(value: unknown) { return encryptWithKeyring("browser-audit", value); }
function decrypt(value: unknown) { return decryptWithKeyring("browser-audit", value).plaintext; }

async function readLedger(ownerId: string) {
  try {
    const raw = JSON.parse(await readFile(ownerPath(ownerId), "utf8")) as unknown;
    const ledger = ledgerSchema.parse(JSON.parse(decrypt(raw)));
    if (ledger.ownerId !== ownerId) throw new Error("Browser audit ownership could not be verified.");
    return ledger;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      return ledgerSchema.parse({ version: 1, ownerId, events: [] });
    }
    throw error;
  }
}

async function atomicWrite(ownerId: string, value: unknown) {
  const target = ownerPath(ownerId);
  await mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
  const temporary = `${target}.${randomUUID()}.tmp`;
  await writeFile(temporary, JSON.stringify(encrypt(value)), { encoding: "utf8", mode: 0o600 });
  await rename(temporary, target);
}

async function withMutation<T>(operation: () => Promise<T>) {
  const previous = mutationTail;
  let release!: () => void;
  mutationTail = new Promise<void>((resolve) => { release = resolve; });
  await previous;
  try {
    return await operation();
  } finally {
    release();
  }
}

export function sanitizeBrowserAuditLocation(value: string | null | undefined) {
  if (!value) return null;
  try {
    const url = new URL(value);
    if (!/^https?:$/.test(url.protocol)) return null;
    return `${url.origin}${url.pathname}`.slice(0, 1_024);
  } catch {
    return null;
  }
}

export async function recordBrowserAuditEvent(ownerId: string, input: BrowserAuditInput) {
  return withMutation(async () => {
    const ledger = await readLedger(ownerId);
    const now = input.createdAt ? new Date(input.createdAt) : new Date();
    const event = auditEventSchema.parse({
      ...input,
      location: sanitizeBrowserAuditLocation(input.location),
      id: `browser_${randomUUID()}`,
      createdAt: now.toISOString(),
    });
    const limits = browserAuditLimits();
    const cutoff = now.getTime() - limits.retentionDays * 86_400_000;
    const events = [...ledger.events.filter((candidate) => Date.parse(candidate.createdAt) >= cutoff), event]
      .slice(-limits.maxEventsPerOwner);
    await atomicWrite(ownerId, ledgerSchema.parse({ version: 1, ownerId, events }));
    return event;
  });
}

export async function listBrowserAuditEvents(
  ownerId: string,
  threadId: string,
  workspaceKey: string,
  limit = 80,
) {
  const ledger = await readLedger(ownerId);
  const boundedLimit = Math.max(1, Math.min(200, Math.floor(limit)));
  return ledger.events
    .filter((event) => event.threadId === threadId && event.workspaceKey === workspaceKey)
    .slice(-boundedLimit)
    .reverse();
}
