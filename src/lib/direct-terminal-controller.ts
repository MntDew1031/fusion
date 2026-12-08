export interface DirectTerminalExecution {
  command: string;
  requestedCwd: string;
  changesDirectory: boolean;
}

export function directTerminalDimensions(width: number, height: number) {
  return {
    cols: Math.max(40, Math.min(240, Math.floor(width / 7.2))),
    rows: Math.max(8, Math.min(100, Math.floor(height / 17))),
  };
}

export function resolveDirectTerminalExecution(rawCommand: string, cwd: string): DirectTerminalExecution {
  const command = rawCommand.trim();
  const cdMatch = command.match(/^cd(?:\s+(.+))?$/);
  if (!cdMatch) return { command, requestedCwd: cwd, changesDirectory: false };

  const target = (cdMatch[1] ?? ".").trim().replace(/^['"]|['"]$/g, "");
  const segments = (target.startsWith("/") ? [] : cwd === "." ? [] : cwd.split("/"))
    .concat(target.split("/"))
    .filter((segment) => segment && segment !== ".");
  const resolved: string[] = [];
  for (const segment of segments) {
    if (segment === "..") resolved.pop();
    else resolved.push(segment);
  }
  return {
    command: "pwd",
    requestedCwd: resolved.join("/") || ".",
    changesDirectory: true,
  };
}

export function nextDirectTerminalHistoryIndex(
  direction: "ArrowUp" | "ArrowDown",
  currentIndex: number,
  historyLength: number,
) {
  if (historyLength <= 0) return -1;
  return direction === "ArrowUp"
    ? Math.min(historyLength - 1, currentIndex + 1)
    : Math.max(-1, currentIndex - 1);
}
