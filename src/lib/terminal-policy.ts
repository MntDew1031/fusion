import path from "node:path";

export const MOUNTED_EXECUTION_UNAVAILABLE = "Mounted commands require an isolated execution runtime.";

export const BLOCKED_EXECUTABLES = new Set([
  "bash",
  "chmod",
  "chown",
  "dd",
  "kill",
  "mkfs",
  "mount",
  "rm",
  "sh",
  "shutdown",
  "sudo",
]);

export function tokenizeCommandLine(commandLine: string) {
  if (/[\n\r;&|<>`]/.test(commandLine) || commandLine.includes("$(")) {
    throw new Error("Shell operators, redirects, substitutions, and command chains are not enabled in the direct terminal.");
  }

  const tokens: string[] = [];
  let token = "";
  let quote: "'" | '"' | null = null;
  let escaped = false;

  for (const character of commandLine.trim()) {
    if (escaped) {
      token += character;
      escaped = false;
      continue;
    }
    if (character === "\\" && quote !== "'") {
      escaped = true;
      continue;
    }
    if (quote) {
      if (character === quote) quote = null;
      else token += character;
      continue;
    }
    if (character === "'" || character === '"') {
      quote = character;
      continue;
    }
    if (/\s/.test(character)) {
      if (token) {
        tokens.push(token);
        token = "";
      }
      continue;
    }
    token += character;
  }

  if (escaped || quote) throw new Error("The command contains an unfinished escape or quote.");
  if (token) tokens.push(token);
  if (tokens.length === 0) throw new Error("Enter a command to run.");
  return tokens;
}

export function validatedTerminalCommand(commandLine: string) {
  const [executable, ...args] = tokenizeCommandLine(commandLine);
  if (!/^[a-zA-Z0-9._-]+$/.test(executable) || BLOCKED_EXECUTABLES.has(executable)) {
    throw new Error(`Executable '${executable}' is blocked by the workspace policy.`);
  }
  if (args.length > 80 || args.some((argument) => argument.length > 2_000)) {
    throw new Error("The command has too many or excessively long arguments.");
  }
  return { executable, args, command: [executable, ...args].join(" ") };
}

export function resolveTerminalCwd(workspaceRoot: string, cwd = ".") {
  const normalized = cwd.trim().replaceAll("\\", "/") || ".";
  if (normalized.startsWith("/") || normalized.includes("\0") || normalized.split("/").some((segment) => segment === "..")) {
    throw new Error("The command working directory must stay inside the workspace.");
  }
  return path.resolve(workspaceRoot, normalized);
}
