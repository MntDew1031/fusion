import { createHash } from "node:crypto";
import { APPEARANCE_BOOTSTRAP } from "../theme";

export const NATIVE_CONSENT_SCRIPT = `document.querySelector("form").addEventListener("submit", function (event) {
  if (this.dataset.submitted || !event.submitter) { event.preventDefault(); return; }
  this.dataset.submitted = "true";
  const decision = document.createElement("input");
  decision.type = "hidden";
  decision.name = "decision";
  decision.value = event.submitter.value;
  this.append(decision);
  this.querySelectorAll("button").forEach(function (button) { button.disabled = true; });
  document.getElementById("return-status").textContent = "Returning to Fusion…";
});`;

const PAGE_STYLES = `
  body { margin: 0; min-height: 100dvh; display: grid; place-items: center; padding: var(--spectrum-space-lg);
    box-sizing: border-box; background: var(--spectrum-canvas); color: var(--spectrum-text);
    font: var(--spectrum-type-body)/1.5 var(--font-sans); }
  main { max-width: 480px; box-sizing: border-box; padding: var(--spectrum-space-xl);
    border: 1px solid var(--spectrum-separator); border-radius: var(--spectrum-radius-panel); background: var(--spectrum-context-panel); }
  h1 { margin: 0; font-size: var(--spectrum-type-large-heading); }
  p { color: var(--spectrum-secondary); overflow-wrap: anywhere; }
  form { display: flex; flex-wrap: wrap; gap: var(--spectrum-space-sm); }
  button { min-height: 44px; padding: 0 var(--spectrum-space-md); font: inherit; cursor: pointer;
    border: 1px solid var(--border); border-radius: var(--spectrum-radius-md); background: var(--surface-2); color: var(--text); }
  button[value="allow"] { background: var(--spectrum-primary-button); color: var(--spectrum-primary-button-text); }
  button:focus-visible { outline: 2px solid var(--app-accent); outline-offset: 2px; }
`;

const digest = (value: string) => `'sha256-${createHash("sha256").update(value).digest("base64")}'`;
const appearance = `style-src 'self' ${digest(PAGE_STYLES)}; script-src ${digest(APPEARANCE_BOOTSTRAP)}`;

// Next headers override route responses; both must use this exact policy.
export const NATIVE_CONSENT_CSP = `default-src 'none'; base-uri 'none'; form-action 'self' com.obsidian-raven.fusion.mac.dev: com.obsidian-raven.fusion.ios:; frame-ancestors 'none'; ${appearance} ${digest(NATIVE_CONSENT_SCRIPT)}`;
export const NATIVE_BROWSER_ERROR_CSP = `default-src 'none'; base-uri 'none'; frame-ancestors 'none'; ${appearance}`;
export const NATIVE_BROWSER_APPEARANCE_HEAD = `<script>${APPEARANCE_BOOTSTRAP}</script><link rel="stylesheet" href="/spectrum.css"><style>${PAGE_STYLES}</style>`;
