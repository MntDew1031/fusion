import "server-only";

import { createHash, randomUUID } from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import { extensionProvenanceSchema, extensionRevocation, userExtensionProvenance } from "@/lib/extension-governance";

export const USER_WORKFLOW_LIMIT = 16;
export const USER_WORKFLOW_STEP_LIMIT = 6;
export const USER_WORKFLOW_TOTAL_INSTRUCTION_LIMIT = 120_000;

const workspaceKeySchema = z.string().trim().min(1).max(120).regex(/^[a-z0-9-]+$/);

export const userWorkflowStepSchema = z.object({
  id: z.string().uuid(),
  title: z.string().trim().min(1).max(80),
  instructions: z.string().trim().min(1).max(4_000),
});

export const userWorkflowInputSchema = z.object({
  name: z.string().trim().min(1).max(64).regex(/^[a-z0-9]+(?:-[a-z0-9]+)*$/),
  description: z.string().trim().min(1).max(600),
  steps: z.array(userWorkflowStepSchema).min(1).max(USER_WORKFLOW_STEP_LIMIT),
});

export const userWorkflowSchema = userWorkflowInputSchema.extend({
  id: z.string().uuid(),
  enabledWorkspaceKeys: z.array(workspaceKeySchema).max(32),
  createdAt: z.string().datetime(),
  updatedAt: z.string().datetime(),
  provenance: extensionProvenanceSchema.optional(),
});

const userWorkflowCatalogSchema = z.object({
  version: z.literal(1),
  workflows: z.array(userWorkflowSchema).max(USER_WORKFLOW_LIMIT),
});

export const userWorkflowCreateSchema = userWorkflowInputSchema.extend({
  workspaceKey: workspaceKeySchema,
  enabled: z.boolean().default(true),
});

export const userWorkflowUpdateSchema = userWorkflowInputSchema.partial().extend({
  id: z.string().uuid(),
  workspaceKey: workspaceKeySchema.optional(),
  enabled: z.boolean().optional(),
}).refine(
  (value) => value.name !== undefined || value.description !== undefined || value.steps !== undefined || value.enabled !== undefined,
  { message: "At least one workflow setting is required." },
);

export type UserWorkflow = z.infer<typeof userWorkflowSchema>;

export class UserWorkflowStoreError extends Error {
  readonly status: number;

  constructor(message: string, status = 400) {
    super(message);
    this.status = status;
  }
}

function workflowsRoot() {
  return path.resolve(
    /* turbopackIgnore: true */
    process.env.FUSION_WORKFLOWS_DATA_ROOT ??
      (process.env.NODE_ENV === "production"
        ? "/data/workflows"
        : path.join(process.cwd(), ".fusion-data/workflows")),
  );
}

function ownerPath(ownerId: string) {
  const safeOwner = createHash("sha256").update(ownerId).digest("hex");
  return path.join(workflowsRoot(), `${safeOwner}.json`);
}

async function readCatalog(ownerId: string) {
  try {
    return userWorkflowCatalogSchema.parse(JSON.parse(await readFile(ownerPath(ownerId), "utf8")));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      return { version: 1 as const, workflows: [] };
    }
    throw error;
  }
}

async function writeCatalog(ownerId: string, workflows: UserWorkflow[]) {
  const parsed = userWorkflowCatalogSchema.parse({ version: 1, workflows });
  const target = ownerPath(ownerId);
  await mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
  const temporary = `${target}.${randomUUID()}.tmp`;
  await writeFile(temporary, JSON.stringify(parsed), { encoding: "utf8", mode: 0o600 });
  await rename(temporary, target);
  return parsed.workflows;
}

function assertInstructionBudget(workflows: UserWorkflow[]) {
  const total = workflows.reduce(
    (sum, workflow) => sum + workflow.steps.reduce(
      (stepSum, step) => stepSum + new TextEncoder().encode(step.instructions).byteLength,
      0,
    ),
    0,
  );
  if (total > USER_WORKFLOW_TOTAL_INSTRUCTION_LIMIT) {
    throw new UserWorkflowStoreError("The workflow library exceeds Fusion's 120 KB instruction budget.", 413);
  }
}

function sortWorkflows(workflows: UserWorkflow[]) {
  return [...workflows].sort((left, right) => left.name.localeCompare(right.name));
}

export async function listUserWorkflows(ownerId: string): Promise<UserWorkflow[]> {
  return sortWorkflows((await readCatalog(ownerId)).workflows);
}

export async function createUserWorkflow(ownerId: string, input: unknown): Promise<UserWorkflow> {
  const parsed = userWorkflowCreateSchema.parse(input);
  const catalog = await readCatalog(ownerId);
  if (catalog.workflows.length >= USER_WORKFLOW_LIMIT) {
    throw new UserWorkflowStoreError(`Each Fusion identity can save up to ${USER_WORKFLOW_LIMIT} workflows.`, 409);
  }
  if (catalog.workflows.some((workflow) => workflow.name === parsed.name)) {
    throw new UserWorkflowStoreError(`A workflow named ${parsed.name} already exists.`, 409);
  }
  const now = new Date().toISOString();
  const workflow = userWorkflowSchema.parse({
    id: randomUUID(),
    name: parsed.name,
    description: parsed.description,
    steps: parsed.steps,
    enabledWorkspaceKeys: parsed.enabled ? [parsed.workspaceKey] : [],
    createdAt: now,
    updatedAt: now,
    provenance: userExtensionProvenance({ name: parsed.name, description: parsed.description, steps: parsed.steps }, now),
  });
  const next = [...catalog.workflows, workflow];
  assertInstructionBudget(next);
  await writeCatalog(ownerId, next);
  return workflow;
}

export async function updateUserWorkflow(ownerId: string, input: unknown): Promise<UserWorkflow> {
  const parsed = userWorkflowUpdateSchema.parse(input);
  const catalog = await readCatalog(ownerId);
  const index = catalog.workflows.findIndex((workflow) => workflow.id === parsed.id);
  if (index < 0) throw new UserWorkflowStoreError("Workflow not found.", 404);
  if (parsed.name && catalog.workflows.some((workflow, workflowIndex) => workflowIndex !== index && workflow.name === parsed.name)) {
    throw new UserWorkflowStoreError(`A workflow named ${parsed.name} already exists.`, 409);
  }

  const current = catalog.workflows[index];
  const enabledWorkspaceKeys = new Set(current.enabledWorkspaceKeys);
  if (parsed.enabled !== undefined) {
    if (!parsed.workspaceKey) throw new UserWorkflowStoreError("A workspace is required to change workflow availability.");
    if (parsed.enabled) enabledWorkspaceKeys.add(parsed.workspaceKey);
    else enabledWorkspaceKeys.delete(parsed.workspaceKey);
  }
  const workflow = userWorkflowSchema.parse({
    ...current,
    ...(parsed.name === undefined ? {} : { name: parsed.name }),
    ...(parsed.description === undefined ? {} : { description: parsed.description }),
    ...(parsed.steps === undefined ? {} : { steps: parsed.steps }),
    enabledWorkspaceKeys: [...enabledWorkspaceKeys].sort(),
    updatedAt: new Date().toISOString(),
    provenance: current.provenance ?? userExtensionProvenance({ name: current.name, description: current.description, steps: current.steps }, current.createdAt),
  });
  const next = [...catalog.workflows];
  next[index] = workflow;
  assertInstructionBudget(next);
  await writeCatalog(ownerId, next);
  return workflow;
}

export async function deleteUserWorkflow(ownerId: string, id: string) {
  const parsedId = z.string().uuid().parse(id);
  const catalog = await readCatalog(ownerId);
  const next = catalog.workflows.filter((workflow) => workflow.id !== parsedId);
  if (next.length === catalog.workflows.length) throw new UserWorkflowStoreError("Workflow not found.", 404);
  await writeCatalog(ownerId, next);
}

export async function getEnabledUserWorkflow(ownerId: string, id: string, workspaceKey: string) {
  const parsedId = z.string().uuid().parse(id);
  const safeWorkspaceKey = workspaceKeySchema.parse(workspaceKey);
  const workflow = (await listUserWorkflows(ownerId)).find((entry) => entry.id === parsedId);
  if (!workflow) throw new UserWorkflowStoreError("Workflow not found.", 404);
  if (!workflow.enabledWorkspaceKeys.includes(safeWorkspaceKey)) {
    throw new UserWorkflowStoreError("Enable this workflow for the current workspace before using it.", 409);
  }
  if (await extensionRevocation(ownerId, "workflow", workflow.id)) throw new UserWorkflowStoreError("This workflow was revoked by extension governance.", 403);
  return workflow;
}
