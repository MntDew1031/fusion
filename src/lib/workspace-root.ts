import { z } from "zod";

export const MANAGED_WORKTREE_DIRECTORY = ".git/fusion-worktrees";

export const managedWorktreeNameSchema = z.string().trim().min(1).max(64).regex(
  /^[a-zA-Z0-9][a-zA-Z0-9._-]*$/,
  "Worktree names must use 1–64 letters, numbers, dots, underscores, or hyphens.",
).refine((value) => value !== "." && value !== ".." && !value.endsWith(".lock"), {
  message: "Choose a different worktree name.",
});

export function safeManagedWorktreeName(input: string) {
  return managedWorktreeNameSchema.parse(input);
}

export function managedWorktreeRoot(name: string) {
  return `${MANAGED_WORKTREE_DIRECTORY}/${safeManagedWorktreeName(name)}`;
}

export const workspaceRootSchema = z.string().trim().min(1).max(96).transform((value, context) => {
  const normalized = value.replaceAll("\\", "/").replace(/^\.\//, "").replace(/\/+$/, "") || ".";
  if (normalized === ".") return normalized;
  const prefix = `${MANAGED_WORKTREE_DIRECTORY}/`;
  if (!normalized.startsWith(prefix)) {
    context.addIssue({ code: "custom", message: "Workspace roots must use a Fusion-managed Git worktree." });
    return z.NEVER;
  }
  const name = normalized.slice(prefix.length);
  const parsedName = managedWorktreeNameSchema.safeParse(name);
  if (!parsedName.success) {
    context.addIssue({ code: "custom", message: parsedName.error.issues[0]?.message ?? "Invalid managed worktree root." });
    return z.NEVER;
  }
  return managedWorktreeRoot(parsedName.data);
});

export function safeWorkspaceRoot(input?: string | null) {
  return workspaceRootSchema.parse(input?.trim() || ".");
}

export function managedWorktreeNameFromRoot(input?: string | null) {
  const root = safeWorkspaceRoot(input);
  return root === "." ? null : root.slice(`${MANAGED_WORKTREE_DIRECTORY}/`.length);
}
