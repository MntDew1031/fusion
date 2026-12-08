import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import "./assert-spectrum-parity.mts";

const css = await readFile(new URL("../src/app/globals.css", import.meta.url), "utf8");
const theme = await readFile(new URL("../public/spectrum.css", import.meta.url), "utf8");
const audit = await readFile(new URL("../design-system/fusion/TOKEN-AUDIT.md", import.meta.url), "utf8");
const toolCard = await readFile(new URL("../src/components/chat/tool-execution-card.tsx", import.meta.url), "utf8");
const browser = await readFile(new URL("../src/components/agent-browser.tsx", import.meta.url), "utf8");

const count = (pattern: RegExp) => css.match(pattern)?.length ?? 0;
const declarationValues = (property: string) => [...css.matchAll(new RegExp(`${property}:\\s*([^;]+);`, "g"))]
  .map((match) => match[1]?.trim() ?? "");
const nonTokenValues = (property: string) => declarationValues(property)
  .filter((value) => !value.startsWith("var(") && value !== "none");

const ceilings = {
  colors: 878,
  radii: 306,
  shadows: 110,
  spacing: 1_471,
} as const;

assert.ok(count(/#[0-9a-fA-F]{3,8}\b|rgba?\([^)]*\)|hsla?\([^)]*\)/g) <= ceilings.colors, "raw CSS color debt must not increase");
assert.ok(nonTokenValues("border-radius").length <= ceilings.radii, "numeric radius debt must not increase");
assert.ok(nonTokenValues("box-shadow").length <= ceilings.shadows, "literal shadow debt must not increase");
assert.ok([...css.matchAll(/(?:padding|margin|gap):\s*([^;]+);/g)].filter((match) => !match[1]?.trim().startsWith("var(")).length <= ceilings.spacing, "literal spacing debt must not increase");

for (const variable of ["--canvas", "--surface-1", "--border-soft", "--text", "--muted", "--accent", "--success", "--warning", "--danger"]) {
  assert.match(theme, new RegExp(`${variable}\\s*:\\s*var\\(--spectrum-`), `${variable} must resolve to a Spectrum token`);
}

assert.match(css, /@media \(forced-colors: active\)/);
assert.match(css, /outline: 2px solid Highlight/);
assert.match(css, /border-style: double/);
assert.match(toolCard, /executionState\.label/, "tool states need visible text, not color-only meaning");
assert.match(toolCard, /toolExecutionRetryLabel/, "terminal receipts need visible retry evidence");
assert.match(browser, /"READY"/, "browser readiness needs a visible label");
assert.match(browser, /INPUT · \$\{interactionLatencyMs\} MS/, "browser degradation must retain measured text");
assert.match(audit, /Measured legacy debt/);
assert.match(audit, /debt ceilings, not targets/i);

console.log("Fusion theme-token debt ceiling and non-color state regression passed.");
