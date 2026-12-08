export const WEB_CODE_WORKSPACE_NOTICE = "Code, terminal and Git are in the Fusion Mac app.";
// Subscription CLIs share the web process's filesystem until an isolated runner is available.
export const WEB_SUBSCRIPTION_RUNTIME_AVAILABLE = false;

const codeWorkspaceTools = new Set([
  "get-repository-context", "read-editor", "read-editor-state", "apply-code-change", "run-terminal-command",
  "verify-workspace", "multi-file-implementation",
]);

export function isWebCodeWorkspaceTool(name: string): boolean {
  const tool = name.replace(/^tool-/i, "").replace(/^workflow-/i, "")
    .replace(/([a-z0-9])([A-Z])/g, "$1-$2").replaceAll("_", "-").toLowerCase();
  return tool.startsWith("mastra-workspace-") || codeWorkspaceTools.has(tool);
}
