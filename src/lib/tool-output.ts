export type ToolOutputChannelKind = "stdout" | "stderr";

export interface ToolOutputChannel {
  readonly kind: ToolOutputChannelKind;
  readonly label: "Standard output" | "Standard error";
  readonly content: string;
  readonly truncated: boolean;
}

export interface ToolOutputPresentation {
  readonly exitCode: number | null;
  readonly channels: readonly ToolOutputChannel[];
}

const MAX_CHANNEL_CHARACTERS = 32_000;

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function firstString(records: readonly Record<string, unknown>[], key: ToolOutputChannelKind) {
  for (const record of records) {
    const value = record[key];
    if (typeof value === "string" && value.trim()) return value;
  }
  return "";
}

function boundedChannel(content: string) {
  if (content.length <= MAX_CHANNEL_CHARACTERS) return { content, truncated: false };
  return {
    content: `${content.slice(0, MAX_CHANNEL_CHARACTERS)}\n… output truncated by Fusion`,
    truncated: true,
  };
}

export function toolOutputPresentation(output: unknown, errorText?: string): ToolOutputPresentation {
  const root = isRecord(output) ? output : null;
  const nestedResult = root && isRecord(root.result) ? root.result : null;
  const records = [nestedResult, root].filter((record): record is Record<string, unknown> => Boolean(record));
  const stdout = firstString(records, "stdout");
  const structuredStderr = firstString(records, "stderr");
  const stderr = structuredStderr || errorText?.trim() || "";
  const exitCode = records.find((record) => typeof record.exitCode === "number")?.exitCode;
  const channels: ToolOutputChannel[] = [];

  if (stdout) {
    const bounded = boundedChannel(stdout);
    channels.push({ kind: "stdout", label: "Standard output", ...bounded });
  }
  if (stderr) {
    const bounded = boundedChannel(stderr);
    channels.push({ kind: "stderr", label: "Standard error", ...bounded });
  }

  return {
    exitCode: typeof exitCode === "number" && Number.isFinite(exitCode) ? exitCode : null,
    channels,
  };
}
