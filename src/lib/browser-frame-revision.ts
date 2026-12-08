export function shouldPresentBrowserFrame({
  hasCurrentFrame,
  currentRevision,
  nextRevision,
}: {
  readonly hasCurrentFrame: boolean;
  readonly currentRevision: number;
  readonly nextRevision: number;
}) {
  if (!hasCurrentFrame) return true;
  if (!Number.isSafeInteger(nextRevision)) return true;
  return nextRevision > currentRevision;
}
