import "server-only";

import { createHash, randomUUID } from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import {
  capUserToolPolicy,
  configuredMaximumAgentAccess,
  DEFAULT_USER_TOOL_POLICY,
  maximumToolPolicy,
  userToolPolicySchema,
  type UserToolPolicy,
} from "@/lib/agent-access";

function policyRoot() {
  return path.resolve(
    /* turbopackIgnore: true */
    process.env.FUSION_POLICY_DATA_ROOT ??
      (process.env.NODE_ENV === "production"
        ? "/data/policies"
        : path.join(process.cwd(), ".fusion-data/policies")),
  );
}

function ownerPath(ownerId: string) {
  const safeOwner = createHash("sha256").update(ownerId).digest("hex");
  return path.join(policyRoot(), `${safeOwner}.json`);
}

export async function readUserToolPolicy(ownerId: string): Promise<UserToolPolicy> {
  try {
    const parsed = userToolPolicySchema.parse(JSON.parse(await readFile(ownerPath(ownerId), "utf8")));
    return capUserToolPolicy(parsed);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      return capUserToolPolicy(DEFAULT_USER_TOOL_POLICY);
    }
    throw error;
  }
}

export async function writeUserToolPolicy(ownerId: string, requested: UserToolPolicy) {
  const policy = capUserToolPolicy(userToolPolicySchema.parse(requested));
  const target = ownerPath(ownerId);
  await mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
  const temporary = `${target}.${randomUUID()}.tmp`;
  await writeFile(temporary, JSON.stringify(policy), { encoding: "utf8", mode: 0o600 });
  await rename(temporary, target);
  return policy;
}

export function userToolPolicyEnvelope(policy: UserToolPolicy) {
  const maximumAccess = configuredMaximumAgentAccess();
  return {
    policy: capUserToolPolicy(policy, maximumAccess),
    maximumAccess,
    maximumPolicy: maximumToolPolicy(maximumAccess),
  };
}
