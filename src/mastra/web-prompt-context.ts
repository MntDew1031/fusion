import { type InputProcessor, type ProcessLLMRequestArgs } from "@mastra/core/processors";
import { estimateContextTokens, utf8ByteLength } from "@/lib/context-contributions";

export const WEB_PROMPT_CONTEXT_LIMIT = "The current prompt and instructions exceed the selected model's input budget.";

type Prompt = ProcessLLMRequestArgs["prompt"];
type Message = Prompt[number];

function estimatedMessageTokens(message: Message) {
  if (message.role === "system") return 4 + estimateContextTokens(utf8ByteLength(message.content));
  // Binary image data is decoded by the provider, not tokenized as base64.
  return 4 + message.content.reduce((tokens, part) => {
    if (part.type === "file" && part.mediaType.startsWith("image/")) return tokens + 1_024;
    if (part.type === "text" || part.type === "reasoning") {
      return tokens + estimateContextTokens(utf8ByteLength(part.text));
    }
    return tokens + estimateContextTokens(utf8ByteLength(JSON.stringify(part)));
  }, 0);
}

function usablePrompt(prompt: Prompt, allowTools: boolean, allowReasoning: boolean): Prompt {
  if (allowTools && allowReasoning) return prompt;
  return prompt.flatMap((message): Prompt => {
    if (!allowTools && message.role === "tool") return [];
    if (message.role !== "assistant") return [message];
    const content = message.content.filter((part) =>
      (allowTools || (part.type !== "tool-call" && part.type !== "tool-result")) &&
      (allowReasoning || part.type !== "reasoning"));
    return content.length ? [{ ...message, content }] : [];
  });
}

export const webPromptContextProcessor: InputProcessor = {
  id: "fusion-web-prompt-context",
  processLLMRequest({ prompt, requestContext }) {
    const inputBudget = requestContext?.get("web-input-budget");
    if (typeof inputBudget !== "number") return;
    const supportedPrompt = usablePrompt(prompt, requestContext?.get("web-tools-supported") !== false,
      requestContext?.get("web-reasoning-supported") !== false);
    const latestUser = supportedPrompt.findLastIndex(({ role }) => role === "user");
    const costs = supportedPrompt.map(estimatedMessageTokens);
    let tokens = costs.reduce((total, cost) => total + cost, 0);
    // Drop whole oldest turns so tool results cannot be separated from calls.
    let keepFrom = 0;
    while (tokens > inputBudget && keepFrom < latestUser) {
      const nextTurn = supportedPrompt.findIndex((message, index) => index > keepFrom && message.role === "user");
      // Keep system messages wherever the SDK inserted them.
      for (; keepFrom < nextTurn; keepFrom++) {
        if (supportedPrompt[keepFrom].role !== "system") tokens -= costs[keepFrom];
      }
    }
    if (tokens > inputBudget) throw new Error(WEB_PROMPT_CONTEXT_LIMIT);
    return { prompt: supportedPrompt.filter(({ role }, index) => role === "system" || index >= keepFrom) };
  },
};
