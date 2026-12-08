import { execFile } from "node:child_process";
import { realpath } from "node:fs/promises";
import path from "node:path";
import { promisify } from "node:util";
import { z } from "zod";

const execFileAsync = promisify(execFile);

const testExecutables = new Set([
  "bun",
  "cargo",
  "deno",
  "go",
  "node",
  "npm",
  "npx",
  "pnpm",
  "pytest",
  "python",
  "python3",
  "yarn",
]);

function safeVerificationEnvironment(): NodeJS.ProcessEnv {
  const environment: NodeJS.ProcessEnv = {
    CI: "true",
    NODE_ENV: process.env.NODE_ENV ?? "production",
    NO_COLOR: "1",
    TERM: "dumb",
    TMPDIR: "/tmp",
  };
  for (const key of ["PATH", "HOME", "LANG", "LC_ALL", "TZ", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS"] as const) {
    const value = process.env[key];
    if (value) environment[key] = value;
  }
  return environment;
}

export const verificationCommandSchema = z.object({
  label: z.string().trim().min(1).max(120),
  command: z.string().trim().min(1).max(40),
  args: z.array(z.string().max(500)).max(40).default([]),
  cwd: z.string().trim().max(240).default("."),
  timeoutMs: z.number().int().min(1_000).max(120_000).default(60_000),
});

export const verificationAttemptSchema = z.object({
  attempt: z.number().int().positive(),
  exitCode: z.number().int(),
  stdout: z.string(),
  stderr: z.string(),
  durationMs: z.number().int().nonnegative(),
});

export type VerificationCommand = z.infer<typeof verificationCommandSchema>;
export type VerificationAttempt = z.infer<typeof verificationAttemptSchema>;

function boundedOutput(value: string) {
  return value.length > 64_000
    ? `${value.slice(0, 64_000)}\n… output truncated by Fusion`
    : value;
}

export async function executeVerificationCommand(
  command: VerificationCommand,
  workspaceRoot = process.env.FUSION_WORKSPACE_ROOT ?? process.cwd(),
): Promise<VerificationAttempt> {
  const executable = command.command.trim();
  if (!/^[a-zA-Z0-9._-]+$/.test(executable) || !testExecutables.has(executable)) {
    throw new Error(`'${executable}' is not an allowed verification executable.`);
  }

  const resolvedRoot = path.resolve(workspaceRoot);
  const resolvedCwd = path.resolve(resolvedRoot, command.cwd || ".");
  const [realRoot, realCwd] = await Promise.all([
    realpath(/* turbopackIgnore: true */ resolvedRoot),
    realpath(/* turbopackIgnore: true */ resolvedCwd),
  ]);
  if (realCwd !== realRoot && !realCwd.startsWith(`${realRoot}${path.sep}`)) {
    throw new Error("The verification working directory must stay inside the workspace.");
  }

  const startedAt = Date.now();
  try {
    const result = await execFileAsync(executable, command.args, {
      cwd: realCwd,
      env: safeVerificationEnvironment(),
      timeout: command.timeoutMs,
      maxBuffer: 128_000,
      windowsHide: true,
    });
    return {
      attempt: 1,
      exitCode: 0,
      stdout: boundedOutput(result.stdout),
      stderr: boundedOutput(result.stderr),
      durationMs: Date.now() - startedAt,
    };
  } catch (error) {
    const failure = error as Error & {
      code?: number | string;
      stdout?: string;
      stderr?: string;
    };
    return {
      attempt: 1,
      exitCode: typeof failure.code === "number" ? failure.code : 1,
      stdout: boundedOutput(failure.stdout ?? ""),
      stderr: boundedOutput(failure.stderr ?? failure.message),
      durationMs: Date.now() - startedAt,
    };
  }
}

export async function executeVerificationWithRetries(
  command: VerificationCommand,
  retries: number,
  workspaceRoot?: string,
) {
  const attempts: VerificationAttempt[] = [];
  for (let attempt = 1; attempt <= retries + 1; attempt += 1) {
    const result = await executeVerificationCommand(command, workspaceRoot);
    attempts.push({ ...result, attempt });
    if (result.exitCode === 0) break;
  }
  return attempts;
}
