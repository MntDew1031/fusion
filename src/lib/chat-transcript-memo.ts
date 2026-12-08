export interface ChatTranscriptRowSnapshot<Message> {
  readonly message: Message;
  readonly messageIndex: number;
  readonly streaming: boolean;
  readonly executionRuntime?: unknown;
  readonly showStreamCursor?: boolean;
  readonly renderDependencies: readonly unknown[];
}

export function chatTranscriptRowSnapshotEqual<Message>(
  previous: ChatTranscriptRowSnapshot<Message>,
  next: ChatTranscriptRowSnapshot<Message>,
) {
  if (
    previous.message !== next.message
    || previous.messageIndex !== next.messageIndex
    || previous.streaming !== next.streaming
    || !Object.is(previous.executionRuntime, next.executionRuntime)
    || previous.showStreamCursor !== next.showStreamCursor
    || previous.renderDependencies.length !== next.renderDependencies.length
  ) return false;
  return previous.renderDependencies.every((dependency, index) => Object.is(dependency, next.renderDependencies[index]));
}
