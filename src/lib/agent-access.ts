import { z } from "zod";

export const agentAccessModeSchema = z.enum(["ask", "approve-edits", "full-access"]);

export type AgentAccessMode = z.infer<typeof agentAccessModeSchema>;

export const toolPolicyDecisionSchema = z.enum(["ask", "allow"]);

export const userToolPolicySchema = z.object({
  version: z.literal(1),
  fileEdits: toolPolicyDecisionSchema,
  verification: toolPolicyDecisionSchema,
  agentCommands: toolPolicyDecisionSchema,
});

export type UserToolPolicy = z.infer<typeof userToolPolicySchema>;
export type ToolPolicyCapability = Exclude<keyof UserToolPolicy, "version">;

export const DEFAULT_USER_TOOL_POLICY: UserToolPolicy = {
  version: 1,
  fileEdits: "allow",
  verification: "ask",
  agentCommands: "ask",
};

const ACCESS_RANK: Record<AgentAccessMode, number> = {
  ask: 0,
  "approve-edits": 1,
  "full-access": 2,
};

export function configuredMaximumAgentAccess(): AgentAccessMode {
  const parsed = agentAccessModeSchema.safeParse(process.env.FUSION_MAX_AGENT_ACCESS);
  return parsed.success ? parsed.data : "full-access";
}

export function capAgentAccessMode(
  requested: AgentAccessMode,
  maximum = configuredMaximumAgentAccess(),
) {
  return ACCESS_RANK[requested] <= ACCESS_RANK[maximum] ? requested : maximum;
}

export function agentAccessAllowed(mode: AgentAccessMode, maximum: AgentAccessMode) {
  return ACCESS_RANK[mode] <= ACCESS_RANK[maximum];
}

export function isAgentTerminalTool(toolName: string) {
  return toolName === "runTerminalCommand" ||
    toolName === "run-terminal-command";
}

export function isAgentVerificationTool(toolName: string) {
  return toolName === "verifyWorkspace" || toolName === "verify-workspace";
}

export function isAgentMutationTool(toolName: string) {
  return (
    toolName.startsWith("mcp_") ||
    isAgentTerminalTool(toolName) ||
    isAgentVerificationTool(toolName) ||
    /mastra_workspace_(write|edit|move|copy|mkdir|rmdir|delete)/.test(toolName) ||
    toolName === "applyCodeChange" ||
    toolName === "apply-code-change" ||
    toolName === "multiFileImplementation" ||
    toolName === "multi-file-implementation" ||
    toolName === "workflow-multiFileImplementation"
    || toolName === "writeMemoryVault"
    || toolName === "write-memory-vault"
  );
}

export function toolPolicyCapability(toolName: string): ToolPolicyCapability | null {
  if (isAgentVerificationTool(toolName)) return "verification";
  if (isAgentTerminalTool(toolName)) return "agentCommands";
  if (isAgentMutationTool(toolName)) return "fileEdits";
  return null;
}

export function maximumToolPolicy(maximum = configuredMaximumAgentAccess()): UserToolPolicy {
  return {
    version: 1,
    fileEdits: maximum === "ask" ? "ask" : "allow",
    verification: maximum === "full-access" ? "allow" : "ask",
    agentCommands: maximum === "full-access" ? "allow" : "ask",
  };
}

export function capUserToolPolicy(
  requested: UserToolPolicy,
  maximum = configuredMaximumAgentAccess(),
): UserToolPolicy {
  const ceiling = maximumToolPolicy(maximum);
  return {
    version: 1,
    fileEdits: ceiling.fileEdits === "allow" ? requested.fileEdits : "ask",
    verification: ceiling.verification === "allow" ? requested.verification : "ask",
    agentCommands: ceiling.agentCommands === "allow" ? requested.agentCommands : "ask",
  };
}

export function requiresAgentApproval(
  toolName: string,
  mode: AgentAccessMode,
  policy: UserToolPolicy = DEFAULT_USER_TOOL_POLICY,
) {
  // User-managed MCP servers are external capability boundaries. Their tool
  // annotations and effects are untrusted, so every call stays review-gated
  // even when the surrounding workspace is in Full Access mode.
  if (toolName.startsWith("mcp_")) return true;
  if (!isAgentMutationTool(toolName)) return false;
  if (mode === "full-access") return false;
  if (mode === "approve-edits") {
    const capability = toolPolicyCapability(toolName);
    return capability ? policy[capability] !== "allow" : true;
  }
  return true;
}
