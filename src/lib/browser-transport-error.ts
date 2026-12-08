export function isRecoverableBrowserTransportError(error: unknown) {
  let candidate: unknown = error;
  for (let depth = 0; depth < 4 && candidate; depth += 1) {
    const message = candidate instanceof Error ? candidate.message : String(candidate);
    if (/connection closed|client was disconnected|failed transport|transport.*closed|socket hang up|econnreset|econnrefused|fetch failed|terminated/i.test(message)) {
      return true;
    }
    candidate = candidate instanceof Error ? candidate.cause : undefined;
  }
  return false;
}
