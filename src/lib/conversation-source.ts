import "server-only";

import { presentChatHistory, recallChatHistory } from "@/lib/chat-history";
import { sanitizeMessagesForMastra } from "@/lib/chat-message-safety";
import {
  buildPortableConversation,
  ConversationPortabilityError,
} from "@/lib/conversation-portability";
import {
  chatThreadPresentation,
  titleForPersistedThread,
} from "@/lib/chat-threads";
import { mastra } from "@/mastra";

export async function loadOwnedPortableConversation(ownerId: string, threadId: string) {
  const agent = mastra.getAgentById("coding-agent");
  const memory = await agent.getMemory();
  if (!memory) throw new ConversationPortabilityError("Chat memory is unavailable.", 503);
  const thread = await memory.getThreadById({ threadId });
  if (!thread || thread.resourceId !== ownerId) {
    throw new ConversationPortabilityError("Conversation not found.", 404);
  }
  const records = await recallChatHistory({
    threadId,
    resourceId: ownerId,
    perPage: false,
  });
  const messages = sanitizeMessagesForMastra(presentChatHistory(records));
  const presentation = chatThreadPresentation(thread.metadata);
  return buildPortableConversation({
    threadId,
    title: titleForPersistedThread(messages, thread.title, presentation.renamed),
    sourceUpdatedAt: thread.updatedAt,
    messages,
  });
}
