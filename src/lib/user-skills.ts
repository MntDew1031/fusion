import "server-only";

import { createHash, randomUUID } from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import { createSkill, type InlineSkill } from "@mastra/core/skills";
import { z } from "zod";
import { extensionProvenanceSchema, extensionRevocation, userExtensionProvenance } from "@/lib/extension-governance";

export const USER_SKILL_LIMIT = 24;
export const USER_SKILL_INSTRUCTION_LIMIT = 20_000;
export const USER_SKILL_TOTAL_INSTRUCTION_LIMIT = 120_000;

const workspaceKeySchema = z.string().trim().min(1).max(120).regex(/^[a-z0-9-]+$/);

export const userSkillInputSchema = z.object({
  name: z.string().trim().min(1).max(64).regex(/^[a-z0-9]+(?:-[a-z0-9]+)*$/),
  description: z.string().trim().min(1).max(600),
  instructions: z.string().trim().min(1).max(USER_SKILL_INSTRUCTION_LIMIT),
});

export const userSkillSchema = userSkillInputSchema.extend({
  id: z.string().uuid(),
  enabledWorkspaceKeys: z.array(workspaceKeySchema).max(32),
  createdAt: z.string().datetime(),
  updatedAt: z.string().datetime(),
  provenance: extensionProvenanceSchema.optional(),
});

const userSkillCatalogSchema = z.object({
  version: z.literal(1),
  skills: z.array(userSkillSchema).max(USER_SKILL_LIMIT),
});

export const userSkillCreateSchema = userSkillInputSchema.extend({
  workspaceKey: workspaceKeySchema,
  enabled: z.boolean().default(true),
});

export const userSkillUpdateSchema = userSkillInputSchema.partial().extend({
  id: z.string().uuid(),
  workspaceKey: workspaceKeySchema.optional(),
  enabled: z.boolean().optional(),
}).refine(
  (value) => value.name !== undefined || value.description !== undefined || value.instructions !== undefined || value.enabled !== undefined,
  { message: "At least one skill setting is required." },
);

export type UserSkill = z.infer<typeof userSkillSchema>;
export type UserSkillInput = z.infer<typeof userSkillInputSchema>;

export class UserSkillStoreError extends Error {
  readonly status: number;

  constructor(message: string, status = 400) {
    super(message);
    this.status = status;
  }
}

function skillsRoot() {
  return path.resolve(
    /* turbopackIgnore: true */
    process.env.FUSION_SKILLS_DATA_ROOT ??
      (process.env.NODE_ENV === "production"
        ? "/data/skills"
        : path.join(process.cwd(), ".fusion-data/skills")),
  );
}

function ownerPath(ownerId: string) {
  const safeOwner = createHash("sha256").update(ownerId).digest("hex");
  return path.join(skillsRoot(), `${safeOwner}.json`);
}

async function readCatalog(ownerId: string) {
  try {
    return userSkillCatalogSchema.parse(JSON.parse(await readFile(ownerPath(ownerId), "utf8")));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      return { version: 1 as const, skills: [] };
    }
    throw error;
  }
}

async function writeCatalog(ownerId: string, skills: UserSkill[]) {
  const parsed = userSkillCatalogSchema.parse({ version: 1, skills });
  const target = ownerPath(ownerId);
  await mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
  const temporary = `${target}.${randomUUID()}.tmp`;
  await writeFile(temporary, JSON.stringify(parsed), { encoding: "utf8", mode: 0o600 });
  await rename(temporary, target);
  return parsed.skills;
}

function assertInstructionBudget(skills: UserSkill[]) {
  const total = skills.reduce((sum, skill) => sum + new TextEncoder().encode(skill.instructions).byteLength, 0);
  if (total > USER_SKILL_TOTAL_INSTRUCTION_LIMIT) {
    throw new UserSkillStoreError("The skill library exceeds Fusion's 120 KB instruction budget.", 413);
  }
}

function sortSkills(skills: UserSkill[]) {
  return [...skills].sort((left, right) => left.name.localeCompare(right.name));
}

export async function listUserSkills(ownerId: string): Promise<UserSkill[]> {
  return sortSkills((await readCatalog(ownerId)).skills);
}

export async function createUserSkill(ownerId: string, input: unknown): Promise<UserSkill> {
  const parsed = userSkillCreateSchema.parse(input);
  const catalog = await readCatalog(ownerId);
  if (catalog.skills.length >= USER_SKILL_LIMIT) {
    throw new UserSkillStoreError(`Fusion supports at most ${USER_SKILL_LIMIT} skills per identity.`, 409);
  }
  if (catalog.skills.some((skill) => skill.name === parsed.name)) {
    throw new UserSkillStoreError(`A skill named ${parsed.name} already exists.`, 409);
  }
  const now = new Date().toISOString();
  const skill = userSkillSchema.parse({
    id: randomUUID(),
    name: parsed.name,
    description: parsed.description,
    instructions: parsed.instructions,
    enabledWorkspaceKeys: parsed.enabled ? [parsed.workspaceKey] : [],
    createdAt: now,
    updatedAt: now,
    provenance: userExtensionProvenance({ name: parsed.name, description: parsed.description, instructions: parsed.instructions }, now),
  });
  const next = [...catalog.skills, skill];
  assertInstructionBudget(next);
  await writeCatalog(ownerId, next);
  return skill;
}

export async function updateUserSkill(ownerId: string, input: unknown): Promise<UserSkill> {
  const parsed = userSkillUpdateSchema.parse(input);
  const catalog = await readCatalog(ownerId);
  const index = catalog.skills.findIndex((skill) => skill.id === parsed.id);
  if (index < 0) throw new UserSkillStoreError("Skill not found.", 404);
  if (parsed.name && catalog.skills.some((skill, skillIndex) => skillIndex !== index && skill.name === parsed.name)) {
    throw new UserSkillStoreError(`A skill named ${parsed.name} already exists.`, 409);
  }

  const current = catalog.skills[index];
  const enabledWorkspaceKeys = new Set(current.enabledWorkspaceKeys);
  if (parsed.enabled !== undefined) {
    if (!parsed.workspaceKey) throw new UserSkillStoreError("A workspace is required to change skill availability.");
    if (parsed.enabled) enabledWorkspaceKeys.add(parsed.workspaceKey);
    else enabledWorkspaceKeys.delete(parsed.workspaceKey);
  }
  const skill = userSkillSchema.parse({
    ...current,
    ...(parsed.name === undefined ? {} : { name: parsed.name }),
    ...(parsed.description === undefined ? {} : { description: parsed.description }),
    ...(parsed.instructions === undefined ? {} : { instructions: parsed.instructions }),
    enabledWorkspaceKeys: [...enabledWorkspaceKeys].sort(),
    updatedAt: new Date().toISOString(),
    provenance: current.provenance ?? userExtensionProvenance({ name: current.name, description: current.description, instructions: current.instructions }, current.createdAt),
  });
  const next = [...catalog.skills];
  next[index] = skill;
  assertInstructionBudget(next);
  await writeCatalog(ownerId, next);
  return skill;
}

export async function deleteUserSkill(ownerId: string, id: string) {
  const parsedId = z.string().uuid().parse(id);
  const catalog = await readCatalog(ownerId);
  const next = catalog.skills.filter((skill) => skill.id !== parsedId);
  if (next.length === catalog.skills.length) throw new UserSkillStoreError("Skill not found.", 404);
  await writeCatalog(ownerId, next);
}

export async function enabledUserSkills(ownerId: string, workspaceKey: string): Promise<UserSkill[]> {
  const safeWorkspaceKey = workspaceKeySchema.parse(workspaceKey);
  const candidates = (await listUserSkills(ownerId)).filter((skill) => skill.enabledWorkspaceKeys.includes(safeWorkspaceKey));
  const revocations = await Promise.all(candidates.map((skill) => extensionRevocation(ownerId, "skill", skill.id)));
  return candidates.filter((_, index) => !revocations[index]);
}

export async function enabledMastraSkills(ownerId: string, workspaceKey: string): Promise<InlineSkill[]> {
  return (await enabledUserSkills(ownerId, workspaceKey)).map((skill) => createSkill({
    name: skill.name,
    description: skill.description,
    instructions: skill.instructions,
    "user-invocable": true,
    metadata: {
      source: "fusion-user-skill",
      skillId: skill.id,
      workspaceKey,
    },
  }));
}

export function formatUserSkillsForSubscription(skills: UserSkill[]) {
  if (skills.length === 0) return "No user-managed skills are enabled for this workspace.";
  return `User-managed skills enabled for this workspace:\n${skills.map((skill) => `\n<skill name="${skill.name}">\nDescription: ${skill.description}\n${skill.instructions}\n</skill>`).join("\n")}`;
}
