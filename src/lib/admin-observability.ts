import "server-only";

import { randomUUID } from "node:crypto";
import { mkdir, readFile, readdir, rename, stat, writeFile } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import { decryptWithKeyring, encryptionKeyringStatus, encryptWithKeyring } from "@/lib/encryption-keyring";
import { governanceAuditLimits } from "@/lib/governance-audit";
import { marketplaceTrustStatus } from "@/lib/marketplace-trust";
import { listMemberships } from "@/lib/membership-store";
import { modelBudgetMaximum } from "@/lib/model-budget";

/**
 * Deployment-wide administration for the 0.17 governance milestone.
 *
 * Every figure here is an aggregate. Per-identity records are stored under a
 * SHA-256 of the owner ID, so counting and summing them cannot reveal who they
 * belong to, and nothing in this module returns a file name, owner key, or
 * record body. An administrator learns the shape of the deployment without
 * gaining a read into another identity's data — the role boundary and the
 * storage boundary stay independent.
 */

const suspensionSchema = z.object({
  suspended: z.boolean(),
  reason: z.string().trim().max(300).nullable(),
  updatedAt: z.string().datetime().nullable(),
});
const controlsSchema = z.object({
  version: z.literal(1),
  agentExecution: suspensionSchema,
  browserSessions: suspensionSchema,
  // `.default` (not a union with undefined) is what tolerates the key being
  // absent entirely, which is how a record written before this control existed
  // arrives. Without it, readIncidentControls throws and every agent run fails.
  subscriptionRuntimes: suspensionSchema.default(idleSuspension),
});
export const incidentControlKeySchema = z.enum(["agentExecution", "browserSessions", "subscriptionRuntimes"]);
export type IncidentControlKey = z.infer<typeof incidentControlKeySchema>;
export type IncidentControls = z.infer<typeof controlsSchema>;

export class AdminControlError extends Error {
  readonly status: number;
  constructor(message: string, status: number) {
    super(message);
    this.status = status;
  }
}

let mutationTail = Promise.resolve();

function idleSuspension(): z.infer<typeof suspensionSchema> {
  return { suspended: false, reason: null, updatedAt: null };
}

function root() {
  return path.resolve(
    /* turbopackIgnore: true */ process.env.FUSION_POLICY_DATA_ROOT ??
      (process.env.NODE_ENV === "production" ? "/data/policies" : path.join(process.cwd(), ".fusion-data/policies")),
  );
}

function controlsPath() {
  return path.join(root(), "incident-controls.json");
}

function idleControls(): IncidentControls {
  return controlsSchema.parse({
    version: 1,
    agentExecution: idleSuspension(),
    browserSessions: idleSuspension(),
    subscriptionRuntimes: idleSuspension(),
  });
}

export async function readIncidentControls(): Promise<IncidentControls> {
  try {
    const raw = JSON.parse(await readFile(controlsPath(), "utf8"));
    return controlsSchema.parse(JSON.parse(decryptWithKeyring("incident-controls", raw).plaintext));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return idleControls();
    throw error;
  }
}

async function writeIncidentControls(value: IncidentControls) {
  await mkdir(root(), { recursive: true, mode: 0o700 });
  const target = controlsPath();
  const temporary = `${target}.${randomUUID()}.tmp`;
  await writeFile(temporary, JSON.stringify(encryptWithKeyring("incident-controls", controlsSchema.parse(value))), {
    encoding: "utf8",
    mode: 0o600,
  });
  await rename(temporary, target);
}

/**
 * Suspending a capability is deliberately blunt: it stops the capability for
 * the whole deployment and states why. It never deletes data, so lifting a
 * suspension restores the previous state exactly.
 */
export async function setIncidentControl(input: unknown): Promise<IncidentControls> {
  const parsed = z
    .object({
      control: incidentControlKeySchema,
      suspended: z.boolean(),
      reason: z.string().trim().max(300).optional(),
    })
    .parse(input);

  if (parsed.suspended && !parsed.reason?.trim()) {
    throw new AdminControlError("Suspending a capability requires a reason for the audit record.", 400);
  }

  const previous = mutationTail;
  let release!: () => void;
  mutationTail = new Promise<void>((resolve) => {
    release = resolve;
  });
  await previous;
  try {
    const current = await readIncidentControls();
    const next = controlsSchema.parse({
      ...current,
      [parsed.control]: {
        suspended: parsed.suspended,
        reason: parsed.suspended ? (parsed.reason?.trim() ?? null) : null,
        updatedAt: new Date().toISOString(),
      },
    });
    await writeIncidentControls(next);
    return next;
  } finally {
    release();
  }
}

/**
 * Throws when a capability is suspended so callers fail closed at the point of
 * use rather than relying on the UI to hide a control.
 */
export function assertCapabilityAvailable(controls: IncidentControls, control: IncidentControlKey) {
  const state = controls[control];
  if (!state.suspended) return;
  const because = state.reason ? ` Reason: ${state.reason}` : "";
  throw new AdminControlError(`A Fusion administrator suspended this capability.${because}`, 503);
}

interface StoreInventory {
  readonly store: string;
  readonly records: number;
  readonly bytes: number;
  readonly newestAt: string | null;
}

const INVENTORY_STORES: ReadonlyArray<{ store: string; env: string; production: string; nested?: string }> = [
  { store: "connections", env: "FUSION_CONNECTION_DATA_ROOT", production: "/data/connections" },
  { store: "memory-vaults", env: "FUSION_MEMORY_DATA_ROOT", production: "/data/memory-vaults" },
  { store: "skills", env: "FUSION_SKILLS_DATA_ROOT", production: "/data/skills" },
  { store: "workflows", env: "FUSION_WORKFLOWS_DATA_ROOT", production: "/data/workflows" },
  { store: "mcp-servers", env: "FUSION_MCP_DATA_ROOT", production: "/data/mcp-servers" },
  { store: "git-remotes", env: "FUSION_GIT_REMOTE_DATA_ROOT", production: "/data/git-remotes" },
  { store: "governance-audit", env: "FUSION_AUDIT_DATA_ROOT", production: "/data/governance-audit", nested: "owners" },
  { store: "browser-audit", env: "FUSION_BROWSER_AUDIT_DATA_ROOT", production: "/data/browser-audit" },
  { store: "citation-evidence", env: "FUSION_CITATION_DATA_ROOT", production: "/data/citation-evidence" },
  { store: "chat-shares", env: "FUSION_CHAT_SHARE_DATA_ROOT", production: "/data/chat-shares" },
  { store: "model-budgets", env: "FUSION_MODEL_BUDGET_DATA_ROOT", production: "/data/model-budgets" },
  { store: "extension-governance", env: "FUSION_EXTENSION_GOVERNANCE_DATA_ROOT", production: "/data/extension-governance" },
  { store: "shared-projects", env: "FUSION_SHARED_PROJECT_DATA_ROOT", production: "/data/shared-projects" },
];

function storeRoot(entry: (typeof INVENTORY_STORES)[number]) {
  const configured =
    process.env[entry.env] ??
    (process.env.NODE_ENV === "production"
      ? entry.production
      : path.join(process.cwd(), ".fusion-data", entry.store));
  return entry.nested ? path.join(path.resolve(configured), entry.nested) : path.resolve(configured);
}

/**
 * Counts records by walking directory entries only. File contents are never
 * read here, and the SHA-256 file names are never returned.
 */
async function inventory(entry: (typeof INVENTORY_STORES)[number]): Promise<StoreInventory> {
  const directory = storeRoot(entry);
  try {
    const names = (await readdir(directory)).filter((name) => name.endsWith(".json"));
    let bytes = 0;
    let newest = 0;
    for (const name of names) {
      const info = await stat(path.join(directory, name)).catch(() => null);
      if (!info) continue;
      bytes += info.size;
      newest = Math.max(newest, info.mtimeMs);
    }
    return {
      store: entry.store,
      records: names.length,
      bytes,
      newestAt: newest > 0 ? new Date(newest).toISOString() : null,
    };
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      return { store: entry.store, records: 0, bytes: 0, newestAt: null };
    }
    throw error;
  }
}

const budgetRecordSchema = z.object({
  version: z.literal(1),
  ownerId: z.string(),
  policy: z.object({
    monthlyRequestLimit: z.number(),
    monthlyEstimatedInputTokens: z.number(),
    allowedProviderModes: z.array(z.string()),
  }),
  usage: z.object({
    month: z.string(),
    requests: z.number(),
    estimatedInputTokens: z.number(),
  }),
});

/**
 * Sums current-month consumption across identities. Owner IDs are decrypted to
 * validate the record but are deliberately discarded rather than returned.
 */
async function budgetConsumption() {
  const entry = INVENTORY_STORES.find((candidate) => candidate.store === "model-budgets");
  if (!entry) throw new Error("Model budget store is not registered for observability.");
  const directory = storeRoot(entry);
  const month = new Date().toISOString().slice(0, 7);
  const totals = {
    identities: 0,
    requests: 0,
    estimatedInputTokens: 0,
    identitiesAtRequestLimit: 0,
    identitiesAtInputLimit: 0,
    unreadableRecords: 0,
  };

  let names: string[];
  try {
    names = (await readdir(directory)).filter((name) => name.endsWith(".json"));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return totals;
    throw error;
  }

  for (const name of names) {
    try {
      const raw = JSON.parse(await readFile(path.join(directory, name), "utf8"));
      const record = budgetRecordSchema.parse(JSON.parse(decryptWithKeyring("model-budget", raw).plaintext));
      totals.identities += 1;
      // A stale month has already logically reset; counting it would overstate
      // current consumption.
      if (record.usage.month !== month) continue;
      totals.requests += record.usage.requests;
      totals.estimatedInputTokens += record.usage.estimatedInputTokens;
      if (record.usage.requests >= record.policy.monthlyRequestLimit) totals.identitiesAtRequestLimit += 1;
      if (record.usage.estimatedInputTokens >= record.policy.monthlyEstimatedInputTokens) {
        totals.identitiesAtInputLimit += 1;
      }
    } catch {
      // A record encrypted under a dropped key must surface as a countable
      // problem rather than silently lowering the totals.
      totals.unreadableRecords += 1;
    }
  }
  return totals;
}

export async function readDeploymentObservability() {
  const [stores, budgets, controls, members] = await Promise.all([
    Promise.all(INVENTORY_STORES.map(inventory)),
    budgetConsumption(),
    readIncidentControls(),
    listMemberships().catch(() => []),
  ]);

  return {
    generatedAt: new Date().toISOString(),
    storage: {
      stores,
      totalRecords: stores.reduce((total, entry) => total + entry.records, 0),
      totalBytes: stores.reduce((total, entry) => total + entry.bytes, 0),
    },
    quotas: {
      ceiling: modelBudgetMaximum(),
      consumption: budgets,
    },
    retention: {
      governanceAudit: governanceAuditLimits(),
    },
    membership: {
      total: members.length,
      byRole: {
        admin: members.filter((member) => member.role === "admin").length,
        member: members.filter((member) => member.role === "member").length,
        viewer: members.filter((member) => member.role === "viewer").length,
      },
      suspended: members.filter((member) => member.status === "suspended").length,
    },
    keyring: encryptionKeyringStatus(),
    marketplace: marketplaceTrustStatus(),
    incidentControls: controls,
  };
}
