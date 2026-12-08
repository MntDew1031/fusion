export const DEFAULT_CONTEXT_WINDOW_TOKENS = 8_000;

export type ContextContributionKind = "conversation" | "workspace-file" | "attachment";
export type ContextContributionAction = "exclude" | "restore" | "remove";

export interface ContextContributionSource {
  readonly id: string;
  readonly label: string;
  readonly detail: string;
  readonly kind: ContextContributionKind;
  readonly text?: string;
  readonly byteCount?: number;
  readonly included?: boolean;
  readonly action?: ContextContributionAction;
  readonly targetId?: string;
}

export interface ContextContribution {
  readonly id: string;
  readonly label: string;
  readonly detail: string;
  readonly kind: ContextContributionKind;
  readonly sourceBytes: number;
  readonly contributedBytes: number;
  readonly estimatedTokens: number;
  readonly included: boolean;
  readonly action: ContextContributionAction | null;
  readonly targetId: string;
}

export function utf8ByteLength(value: string) {
  return new TextEncoder().encode(value).byteLength;
}

export function estimateContextTokens(byteCount: number) {
  return byteCount > 0 ? Math.ceil(byteCount / 4) : 0;
}

export function buildContextContributions(
  sources: readonly ContextContributionSource[],
): ContextContribution[] {
  return sources.map((source) => {
    const sourceBytes = source.byteCount ?? utf8ByteLength(source.text ?? "");
    const included = source.included !== false;
    const contributedBytes = included ? sourceBytes : 0;
    return {
      id: source.id,
      label: source.label,
      detail: source.detail,
      kind: source.kind,
      sourceBytes,
      contributedBytes,
      estimatedTokens: estimateContextTokens(contributedBytes),
      included,
      action: source.action ?? null,
      targetId: source.targetId ?? source.id,
    };
  });
}

export function contextContributionTotals(
  contributions: readonly ContextContribution[],
  contextWindowTokens: number,
) {
  const contributedBytes = contributions.reduce(
    (total, contribution) => total + contribution.contributedBytes,
    0,
  );
  const estimatedTokens = contributions.reduce(
    (total, contribution) => total + contribution.estimatedTokens,
    0,
  );
  return {
    contributedBytes,
    estimatedTokens,
    contextWindowTokens,
    percent: Math.min(100, Math.round((estimatedTokens / contextWindowTokens) * 100)),
  };
}
