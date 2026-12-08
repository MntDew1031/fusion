export const FUSION_BROWSER_TOOL_ALLOWLIST = new Set([
  "browser_click",
  "browser_drag",
  "browser_fill_form",
  "browser_find",
  "browser_handle_dialog",
  "browser_hover",
  "browser_mouse_wheel",
  "browser_navigate",
  "browser_navigate_back",
  "browser_press_key",
  "browser_resize",
  "browser_select_option",
  "browser_snapshot",
  "browser_tabs",
  "browser_take_screenshot",
  "browser_type",
  "browser_wait_for",
]);

const browserAgentToolPrefix = "mcp_browser_";

export function isBrowserAgentToolName(name: string) {
  return name.startsWith(browserAgentToolPrefix)
    && FUSION_BROWSER_TOOL_ALLOWLIST.has(name.slice(browserAgentToolPrefix.length).replace(/__[\w-]{22}$/, ""));
}

export function browserAgentToolName(name: string, leaseId: string) {
  const lease = Buffer.from(leaseId.replaceAll("-", ""), "hex").toString("base64url");
  return name + "__" + lease;
}
