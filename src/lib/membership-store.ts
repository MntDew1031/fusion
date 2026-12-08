import "server-only";
import { createHash, randomUUID } from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import { decryptWithKeyring, encryptWithKeyring } from "@/lib/encryption-keyring";
import type { FusionAccessIdentity } from "@/lib/access-allowlist";

export const membershipRoleSchema = z.enum(["admin", "member", "viewer"]);
export const membershipStatusSchema = z.enum(["invited", "active", "suspended"]);

const DEFAULT_INVITATION_DAYS = 14;

/**
 * `invited` is a pre-authorization, not access. An invitation carries an email
 * and a role but no WorkOS user ID; it binds to the exact identity that first
 * signs in with a matching address, and only before it expires. That keeps
 * enrollment invitation-only while the administrator surface replaces the
 * single-owner environment allowlist.
 */
const memberSchema = z
  .object({
    id: z.string().uuid(),
    email: z.string().trim().email().max(320).nullable(),
    userId: z.string().trim().min(1).max(200).nullable(),
    role: membershipRoleSchema,
    status: membershipStatusSchema,
    expiresAt: z.string().datetime().nullable().default(null),
    acceptedAt: z.string().datetime().nullable().default(null),
    createdAt: z.string().datetime(),
    updatedAt: z.string().datetime(),
  })
  .refine((value) => Boolean(value.email || value.userId), { message: "Membership requires an email or WorkOS user ID." })
  .refine((value) => value.status !== "invited" || Boolean(value.email), {
    message: "An invitation requires an email address to bind to.",
  });

const storeSchema = z.object({ version: z.literal(1), members: z.array(memberSchema).max(500) });
export type FusionMembership = z.infer<typeof memberSchema>;

function root() { return path.resolve(/* turbopackIgnore: true */ process.env.FUSION_MEMBERSHIP_DATA_ROOT ?? (process.env.NODE_ENV === "production" ? "/data/memberships" : path.join(process.cwd(), ".fusion-data/memberships"))); }
function target() { return path.join(root(), "members.json"); }
async function readStore() { try { return storeSchema.parse(JSON.parse(decryptWithKeyring("memberships", JSON.parse(await readFile(target(), "utf8"))).plaintext)); } catch (error) { if ((error as NodeJS.ErrnoException).code === "ENOENT") return { version: 1 as const, members: [] }; throw error; } }
async function writeStore(members: FusionMembership[]) { await mkdir(root(), { recursive: true, mode: 0o700 }); const temporary = `${target()}.${randomUUID()}.tmp`; await writeFile(temporary, JSON.stringify(encryptWithKeyring("memberships", storeSchema.parse({ version: 1, members }))), { encoding: "utf8", mode: 0o600 }); await rename(temporary, target()); }

export function invitationExpired(member: FusionMembership, now = new Date()) {
  return member.status === "invited" && Boolean(member.expiresAt) && Date.parse(member.expiresAt!) <= now.getTime();
}

export async function listMemberships() {
  return [...(await readStore()).members].sort((a, b) => (a.email ?? a.userId ?? "").localeCompare(b.email ?? b.userId ?? ""));
}

/**
 * Resolves the membership for a signing-in identity, claiming a matching open
 * invitation on first use. Suspended and expired records resolve to null so the
 * caller falls through to the environment allowlist and, failing that, denies.
 */
export async function findMembership(identity: FusionAccessIdentity, now = new Date()) {
  const email = identity.email.trim().toLowerCase();
  const store = await readStore();

  const active = store.members.find(
    (member) => member.status === "active" && (member.userId === identity.id || member.email?.toLowerCase() === email),
  );
  if (active) return active;

  const invitation = store.members.find(
    (member) => member.status === "invited" && member.email?.toLowerCase() === email && !invitationExpired(member, now),
  );
  if (!invitation) return null;

  // Binding the invitation to this WorkOS user ID is what stops the same
  // invitation being reused by a different identity later.
  const claimed = memberSchema.parse({
    ...invitation,
    userId: identity.id,
    status: "active",
    expiresAt: null,
    acceptedAt: now.toISOString(),
    updatedAt: now.toISOString(),
  });
  await writeStore(store.members.map((member) => (member.id === invitation.id ? claimed : member)));
  return claimed;
}

export async function createMembership(input: unknown) {
  const parsed = z
    .object({
      email: z.string().trim().email().max(320).optional(),
      userId: z.string().trim().min(1).max(200).optional(),
      role: membershipRoleSchema,
      invite: z.boolean().optional(),
      expiresInDays: z.number().int().min(1).max(90).optional(),
    })
    .parse(input);

  if (parsed.invite && !parsed.email) throw new Error("An invitation requires an email address.");

  const store = await readStore();
  if (store.members.some((member) => (parsed.userId && member.userId === parsed.userId) || (parsed.email && member.email?.toLowerCase() === parsed.email.toLowerCase()))) {
    throw new Error("That Fusion member already exists.");
  }

  const now = new Date();
  const expiresAt = parsed.invite
    ? new Date(now.getTime() + (parsed.expiresInDays ?? DEFAULT_INVITATION_DAYS) * 86_400_000).toISOString()
    : null;
  const member = memberSchema.parse({
    id: randomUUID(),
    email: parsed.email?.toLowerCase() ?? null,
    userId: parsed.userId ?? null,
    role: parsed.role,
    status: parsed.invite ? "invited" : "active",
    expiresAt,
    acceptedAt: null,
    createdAt: now.toISOString(),
    updatedAt: now.toISOString(),
  });
  await writeStore([...store.members, member]);
  return member;
}

export async function updateMembership(input: unknown) {
  const parsed = z
    .object({
      id: z.string().uuid(),
      role: membershipRoleSchema.optional(),
      status: membershipStatusSchema.optional(),
      renewInvitation: z.boolean().optional(),
      expiresInDays: z.number().int().min(1).max(90).optional(),
    })
    .parse(input);
  const store = await readStore();
  const index = store.members.findIndex((member) => member.id === parsed.id);
  if (index < 0) throw new Error("Fusion member not found.");
  const current = store.members[index];

  if (parsed.status === "invited" && current.status !== "invited") {
    throw new Error("An accepted membership cannot be returned to an invitation.");
  }

  const now = new Date();
  const member = memberSchema.parse({
    ...current,
    ...(parsed.role ? { role: parsed.role } : {}),
    ...(parsed.status ? { status: parsed.status } : {}),
    ...(parsed.renewInvitation && current.status === "invited"
      ? { expiresAt: new Date(now.getTime() + (parsed.expiresInDays ?? DEFAULT_INVITATION_DAYS) * 86_400_000).toISOString() }
      : {}),
    updatedAt: now.toISOString(),
  });
  const members = [...store.members];
  members[index] = member;
  await writeStore(members);
  return member;
}

export async function deleteMembership(id: string) {
  const safe = z.string().uuid().parse(id);
  const store = await readStore();
  const members = store.members.filter((member) => member.id !== safe);
  if (members.length === store.members.length) throw new Error("Fusion member not found.");
  await writeStore(members);
  return { deleted: true };
}

/**
 * The browser never receives a raw WorkOS user ID; an administrator only needs
 * enough to tell two rows apart.
 */
export function membershipSummary(member: FusionMembership) {
  return {
    ...member,
    userId: member.userId ? `…${createHash("sha256").update(member.userId).digest("hex").slice(-8)}` : null,
    expired: invitationExpired(member),
  };
}
