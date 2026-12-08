export const MOUNTED_GIT_UNAVAILABLE = "Mounted Git requires an isolated execution runtime.";

export type GitChange = {
  path: string;
  originalPath?: string;
  staged: string | null;
  unstaged: string | null;
  untracked: boolean;
  conflicted?: boolean;
};

export type GitWorkspaceStatus = {
  repository: true;
  branch: string | null;
  detached: boolean;
  upstream: string | null;
  ahead: number;
  behind: number;
  clean: boolean;
  changes: GitChange[];
  branches?: GitBranchSummary[];
  history?: GitCommitSummary[];
  worktrees?: GitWorktreeSummary[];
};

export type GitBranchSummary = { name: string; current: boolean };
export type GitCommitSummary = { hash: string; shortHash: string; subject: string; author: string; authoredAt: string };
export type GitWorktreeSummary = { name: string; branch: string | null; head: string; current: boolean; dirty: boolean };

export type GitWorkspaceMutation =
  | { action: "stage" | "unstage"; paths: string[] }
  | { action: "commit"; message: string }
  | { action: "create-branch"; name: string }
  | { action: "switch-branch"; name: string }
  | { action: "create-worktree"; name: string; branch: string; startPoint?: string }
  | { action: "remove-worktree"; name: string };

export function safeGitWorktreeName(input: string) {
  const name = input.trim();
  if (!/^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$/.test(name) || name === "." || name === ".." || name.endsWith(".lock")) {
    throw new Error("Worktree names must use 1–64 letters, numbers, dots, underscores, or hyphens.");
  }
  return name;
}

export function managedGitWorktreePath(name: string) {
  return `.git/fusion-worktrees/${safeGitWorktreeName(name)}`;
}

export function safeGitBranchName(input: string) {
  const name = input.trim();
  if (
    !name || name.length > 120 || name.startsWith("-") || name.startsWith("/") || name.endsWith("/") ||
    name.endsWith(".") || name.includes("..") || name.includes("@{") || name.includes("//") ||
    /[\s~^:?*[\\\x00-\x1f\x7f]/.test(name) || name.split("/").some((part) => !part || part.startsWith(".") || part.endsWith(".lock"))
  ) throw new Error("Branch names must be a valid contained Git ref between 1 and 120 characters.");
  return name;
}

export function safeGitPath(input: string) {
  const normalized = input.trim().replaceAll("\\", "/").replace(/^\.\//, "");
  if (
    !normalized ||
    normalized.startsWith("/") ||
    normalized.includes("\0") ||
    normalized.split("/").some((segment) => !segment || segment === "." || segment === "..")
  ) {
    throw new Error("Git paths must remain inside the active workspace.");
  }
  return normalized;
}

export function safeGitCommitMessage(input: string) {
  const message = input.trim();
  if (
    !message ||
    message.length > 160 ||
    /[\r\n\0]/.test(message) ||
    [...message].some((character) => character.charCodeAt(0) < 32)
  ) {
    throw new Error("Commit messages must be a single line between 1 and 160 characters.");
  }
  return message;
}

export function gitMutationArguments(mutation: GitWorkspaceMutation) {
  if (mutation.action === "create-worktree") {
    const branch = safeGitBranchName(mutation.branch);
    const startPoint = mutation.startPoint ? safeGitBranchName(mutation.startPoint) : "HEAD";
    return ["worktree", "add", "-b", branch, managedGitWorktreePath(mutation.name), startPoint] as const;
  }
  if (mutation.action === "remove-worktree") return ["worktree", "remove", managedGitWorktreePath(mutation.name)] as const;
  if (mutation.action === "create-branch") return ["switch", "-c", safeGitBranchName(mutation.name)] as const;
  if (mutation.action === "switch-branch") return ["switch", safeGitBranchName(mutation.name)] as const;
  if (mutation.action === "commit") {
    return ["commit", "-m", safeGitCommitMessage(mutation.message)] as const;
  }
  if (!mutation.paths.length || mutation.paths.length > 20) {
    throw new Error("Select between 1 and 20 workspace paths.");
  }
  const paths = [...new Set(mutation.paths.map(safeGitPath))];
  return mutation.action === "stage"
    ? (["add", "--", ...paths] as const)
    : (["reset", "--quiet", "--", ...paths] as const);
}

export function parseGitWorktrees(output: string): GitWorktreeSummary[] {
  return output.split("\0\0").flatMap((record) => {
    const fields = record.split("\0").filter(Boolean);
    const worktreePath = fields.find((field) => field.startsWith("worktree "))?.slice("worktree ".length) ?? "";
    const marker = "/.git/fusion-worktrees/";
    const markerIndex = worktreePath.lastIndexOf(marker);
    if (markerIndex < 0) return [];
    const rawName = worktreePath.slice(markerIndex + marker.length);
    const parsedName = (() => { try { return safeGitWorktreeName(rawName); } catch { return null; } })();
    if (!parsedName) return [];
    const branchRef = fields.find((field) => field.startsWith("branch "))?.slice("branch ".length) ?? null;
    return [{
      name: parsedName,
      branch: branchRef?.startsWith("refs/heads/") ? branchRef.slice("refs/heads/".length) : null,
      head: fields.find((field) => field.startsWith("HEAD "))?.slice("HEAD ".length) ?? "",
      current: false,
      dirty: false,
    }];
  }).slice(0, 24);
}

export function assertManagedWorktreeLimit(currentCount: number, maximum = 8) {
  if (!Number.isInteger(currentCount) || currentCount < 0 || currentCount >= maximum) {
    throw new Error(`Fusion permits at most ${maximum} managed worktrees per repository.`);
  }
}

export function assertManagedWorktreeBranchAvailable(branches: GitBranchSummary[], branch: string) {
  const safeBranch = safeGitBranchName(branch);
  if (branches.some((candidate) => candidate.name === safeBranch)) {
    throw new Error("Managed worktrees require a new branch name.");
  }
}

export function parseGitBranches(output: string): GitBranchSummary[] {
  return output.split("\n").flatMap((line) => {
    const [marker, ...nameParts] = line.split("\t");
    const name = nameParts.join("\t").trim();
    if (!name) return [];
    return [{ name, current: marker === "*" }];
  }).slice(0, 200);
}

export function parseGitHistory(output: string): GitCommitSummary[] {
  return output.split("\x1e").flatMap((record) => {
    const [hash, shortHash, subject, author, authoredAt] = record.trim().split("\x1f");
    if (!hash || !shortHash || !subject || !author || !authoredAt) return [];
    return [{ hash, shortHash, subject, author, authoredAt }];
  }).slice(0, 50);
}

export function parseGitStatus(output: string): GitWorkspaceStatus {
  const records = output.split("\0");
  let branch: string | null = null;
  let detached = false;
  let upstream: string | null = null;
  let ahead = 0;
  let behind = 0;
  const changes: GitChange[] = [];

  for (let index = 0; index < records.length; index += 1) {
    const record = records[index];
    if (!record) continue;
    if (record.startsWith("# branch.head ")) {
      const head = record.slice("# branch.head ".length);
      detached = head === "(detached)";
      branch = detached ? null : head;
      continue;
    }
    if (record.startsWith("# branch.upstream ")) {
      upstream = record.slice("# branch.upstream ".length) || null;
      continue;
    }
    if (record.startsWith("# branch.ab ")) {
      const match = record.match(/\+(\d+)\s+-(\d+)/);
      ahead = Number(match?.[1] ?? 0);
      behind = Number(match?.[2] ?? 0);
      continue;
    }
    if (record.startsWith("? ")) {
      changes.push({ path: record.slice(2), staged: null, unstaged: null, untracked: true });
      continue;
    }
    if (record.startsWith("1 ")) {
      const fields = record.split(" ");
      const status = fields[1] ?? "..";
      changes.push({
        path: fields.slice(8).join(" "),
        staged: status[0] === "." ? null : status[0],
        unstaged: status[1] === "." ? null : status[1],
        untracked: false,
      });
      continue;
    }
    if (record.startsWith("2 ")) {
      const fields = record.split(" ");
      const status = fields[1] ?? "..";
      changes.push({
        path: fields.slice(9).join(" "),
        originalPath: records[index + 1] || undefined,
        staged: status[0] === "." ? null : status[0],
        unstaged: status[1] === "." ? null : status[1],
        untracked: false,
      });
      index += 1;
      continue;
    }
    if (record.startsWith("u ")) {
      const fields = record.split(" ");
      const status = fields[1] ?? "UU";
      changes.push({
        path: fields.slice(10).join(" "),
        staged: status[0] === "." ? null : status[0],
        unstaged: status[1] === "." ? null : status[1],
        untracked: false,
        conflicted: true,
      });
    }
  }

  return { repository: true, branch, detached, upstream, ahead, behind, clean: changes.length === 0, changes };
}
