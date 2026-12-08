export type CodeApplyMutationOutcome = "applied" | "conflict" | "failed";

export interface CodeApplyMutationResult {
  readonly outcome: CodeApplyMutationOutcome;
  readonly checkpointId: string | null;
  readonly detail: string | null;
}

export async function executeApprovedCodeApply<TReviewed, TMutation extends CodeApplyMutationResult>({
  recordReviewed,
  mutate,
  recordOutcome,
}: {
  readonly recordReviewed: () => Promise<TReviewed>;
  readonly mutate: () => Promise<TMutation>;
  readonly recordOutcome: (result: TMutation) => Promise<void>;
}): Promise<{ reviewed: TReviewed; mutation: TMutation }> {
  const reviewed = await recordReviewed();
  const mutation = await mutate();
  await recordOutcome(mutation);
  return { reviewed, mutation };
}
