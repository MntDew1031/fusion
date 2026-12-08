import "server-only";

import { createHash, randomUUID } from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import { decryptWithKeyring, encryptWithKeyring } from "@/lib/encryption-keyring";

const DEFAULT_RETENTION_DAYS = 90;
const DEFAULT_MAX_EVENTS = 2_000;

export const governanceAuditCategorySchema = z.enum(["identity", "credential", "extension", "git", "runtime", "retention", "policy"]);
export const governanceAuditOutcomeSchema = z.enum(["success", "failure", "blocked"]);
const eventSchema = z.object({
  id: z.string().regex(/^audit_[A-Za-z0-9-]{20,64}$/),
  category: governanceAuditCategorySchema,
  action: z.string().trim().min(1).max(100),
  target: z.string().trim().min(1).max(180),
  workspaceKey: z.string().trim().min(1).max(120).nullable(),
  outcome: governanceAuditOutcomeSchema,
  detail: z.string().trim().max(300).nullable(),
  createdAt: z.string().datetime(),
});
const ledgerSchema = z.object({ version: z.literal(1), ownerId: z.string().min(1).max(320), events: z.array(eventSchema) });
export type GovernanceAuditEvent = z.infer<typeof eventSchema>;
export type GovernanceAuditInput = Omit<GovernanceAuditEvent, "id" | "createdAt"> & { createdAt?: string };
let mutationTail = Promise.resolve();

function bounded(name: string, fallback: number, minimum: number, maximum: number) {
  const value = process.env[name]?.trim() ?? "";
  return /^\d+$/.test(value) ? Math.max(minimum, Math.min(maximum, Number(value))) : fallback;
}
export function governanceAuditLimits() { return { retentionDays: bounded("FUSION_AUDIT_RETENTION_DAYS", DEFAULT_RETENTION_DAYS, 7, 365), maxEventsPerOwner: bounded("FUSION_AUDIT_MAX_EVENTS_PER_OWNER", DEFAULT_MAX_EVENTS, 100, 10_000) }; }
function root() { return path.resolve(/* turbopackIgnore: true */ process.env.FUSION_AUDIT_DATA_ROOT ?? (process.env.NODE_ENV === "production" ? "/data/governance-audit" : path.join(process.cwd(), ".fusion-data/governance-audit"))); }
function ownerPath(ownerId: string) { return path.join(root(), "owners", `${createHash("sha256").update(ownerId).digest("hex")}.json`); }
function encrypt(value: unknown) { return encryptWithKeyring("governance-audit", value); }
function decrypt(value: unknown) { return decryptWithKeyring("governance-audit", value).plaintext; }
async function readLedger(ownerId: string) { try { const ledger = ledgerSchema.parse(JSON.parse(decrypt(JSON.parse(await readFile(ownerPath(ownerId), "utf8"))))); if (ledger.ownerId !== ownerId) throw new Error("Governance audit ownership could not be verified."); return ledger; } catch (error) { if ((error as NodeJS.ErrnoException).code === "ENOENT") return ledgerSchema.parse({ version: 1, ownerId, events: [] }); throw error; } }
async function writeLedger(ownerId: string, ledger: z.infer<typeof ledgerSchema>) { const target = ownerPath(ownerId); await mkdir(path.dirname(target), { recursive: true, mode: 0o700 }); const temporary = `${target}.${randomUUID()}.tmp`; await writeFile(temporary, JSON.stringify(encrypt(ledger)), { encoding: "utf8", mode: 0o600 }); await rename(temporary, target); }
async function withMutation<T>(operation: () => Promise<T>) { const previous = mutationTail; let release!: () => void; mutationTail = new Promise<void>((resolve) => { release = resolve; }); await previous; try { return await operation(); } finally { release(); } }
function prune(events: GovernanceAuditEvent[], now = Date.now()) { const limits = governanceAuditLimits(); const cutoff = now - limits.retentionDays * 86_400_000; return events.filter((event) => Date.parse(event.createdAt) >= cutoff).sort((a, b) => Date.parse(b.createdAt) - Date.parse(a.createdAt)).slice(0, limits.maxEventsPerOwner); }
function safeDetail(value: string | null | undefined) { if (!value) return null; return value.replace(/(?:token|secret|password|key)=\S+/gi, "$1=[redacted]").slice(0, 300); }
export async function recordGovernanceAudit(ownerId: string, input: GovernanceAuditInput) { return withMutation(async () => { const ledger = await readLedger(ownerId); const event = eventSchema.parse({ ...input, id: `audit_${randomUUID()}`, detail: safeDetail(input.detail), createdAt: input.createdAt ?? new Date().toISOString() }); await writeLedger(ownerId, ledgerSchema.parse({ version: 1, ownerId, events: prune([event, ...ledger.events]) })); return event; }); }
export async function listGovernanceAudit(ownerId: string, options: { category?: string | null; limit?: number } = {}) { const ledger = await readLedger(ownerId); const category = options.category ? governanceAuditCategorySchema.parse(options.category) : null; return prune(ledger.events).filter((event) => !category || event.category === category).slice(0, Math.max(1, Math.min(500, options.limit ?? 200))); }
export async function deleteGovernanceAudit(ownerId: string, confirmation: string) { if (confirmation !== "DELETE AUDIT HISTORY") throw new Error("Type DELETE AUDIT HISTORY to clear this audit ledger."); return withMutation(async () => { await writeLedger(ownerId, ledgerSchema.parse({ version: 1, ownerId, events: [] })); return { deleted: true }; }); }
