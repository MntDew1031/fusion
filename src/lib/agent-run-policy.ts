import type { ModelCapabilityProfile } from "@/lib/model-capability";

const EXACT_RESPONSE_PROMPT = /\b(?:reply|respond|return|output|say)\s+(?:with\s+)?exactly\b/i;
const SIMPLE_PROBE_PROMPT = /^\s*(?:test(?:ing)?|ping|hello|hi|hey)\s*[.!?]*\s*$/i;

export type AgentRunPolicy = {
  directResponseOnly: boolean;
  toolChoice: "none" | "required" | undefined;
};

/**
 * Prevents a constrained model from turning a harmless response probe into a
 * fabricated tool envelope. Explicit browser policy always wins because a
 * requested page action still needs a native browser event.
 */
export function agentRunPolicy(options: {
  prompt: string;
  capability: ModelCapabilityProfile;
  browserToolChoice: "none" | "required" | undefined;
}): AgentRunPolicy {
  if (options.browserToolChoice !== undefined) {
    return {
      directResponseOnly: options.browserToolChoice === "none",
      toolChoice: options.browserToolChoice,
    };
  }

  const directResponseOnly = EXACT_RESPONSE_PROMPT.test(options.prompt)
    || (options.capability.id === "compact" && SIMPLE_PROBE_PROMPT.test(options.prompt));
  return {
    directResponseOnly,
    toolChoice: directResponseOnly ? "none" : undefined,
  };
}
