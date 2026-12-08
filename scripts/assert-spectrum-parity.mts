import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const spectrum = await readFile(
  new URL("../apps/macos/Sources/FusionMac/Support/Spectrum.swift", import.meta.url),
  "utf8",
);
const kebab = (name: string) => name.replace(/[A-Z]/g, (letter) => `-${letter.toLowerCase()}`);
const expected = new Map<string, string>();

for (const [swiftGroup, cssGroup] of [
  ["Space", "space"],
  ["Radius", "radius"],
  ["TypeSize", "type"],
  ["Metric", "metric"],
] as const) {
  const group = spectrum.match(new RegExp(`^    enum ${swiftGroup} \\{([\\s\\S]+?)^    \\}`, "m"))?.[1];
  assert.ok(group, `Spectrum.${swiftGroup} must exist`);
  for (const line of group.trim().split(/\r?\n/)) {
    if (!line.trim()) continue;
    const definition = line.trim().match(/^static let (\w+)(?:: CGFloat)? = ([\w.]+)$/);
    assert.ok(definition, `Unrecognized Spectrum.${swiftGroup} token: ${line}`);
    const [, name, value] = definition;
    const cssValue = Number.isFinite(Number(value))
      ? `${value}${name === "bodyLeading" ? "" : "px"}`
      : `var(--spectrum-${cssGroup}-${kebab(value)})`;
    expected.set(`--spectrum-${cssGroup}-${kebab(name)}`, cssValue);
  }
}

function cssColor(hex: string, alpha = "1"): string {
  if (Number(alpha) === 1) return `#${hex}`;
  const channels = hex.match(/../g)?.map((channel) => Number.parseInt(channel, 16)).join(" ");
  return `rgb(${channels} / ${alpha})`;
}

const overlayStart = spectrum.indexOf("    private static func overlay");
assert.ok(overlayStart > 0, "Spectrum.overlay must exist");
const colors = spectrum.slice(0, overlayStart);
const overlayColors = spectrum.match(/adaptive\(light: 0x([\da-f]{6}), dark: 0x([\da-f]{6}), lightAlpha: light, darkAlpha: dark\)/);
assert.ok(overlayColors, "Spectrum.overlay must specify both overlay colors");
const nativeRail = colors.match(/NSColor\(hex: appearance\.bestMatch[^\n]+\? 0x([\da-f]{6}) : 0x([\da-f]{6}), alpha: 1\)/);
assert.ok(nativeRail, "Spectrum.nativeRail must specify both colors");

for (const [, name, expression] of colors.matchAll(/^    static let (\w+)(?:: \w+)? = (.+)$/gm)) {
  const property = `--spectrum-${kebab(name)}`;
  if (name === "nativeRail") continue;
  if (expression.trim() === "Color(nsColor: nativeRail)") {
    expected.set(property, `light-dark(${cssColor(nativeRail[2])}, ${cssColor(nativeRail[1])})`);
    continue;
  }
  const adaptive = expression.match(/^adaptive\(light: 0x([\da-f]{6}), dark: 0x([\da-f]{6})(?:, lightAlpha: ([\d.]+), darkAlpha: ([\d.]+))?\)$/);
  if (adaptive) {
    expected.set(property, `light-dark(${cssColor(adaptive[1], adaptive[3])}, ${cssColor(adaptive[2], adaptive[4])})`);
    continue;
  }
  const overlay = expression.match(/^overlay\(light: ([\d.]+), dark: ([\d.]+)\)$/);
  if (overlay) {
    expected.set(property, `light-dark(${cssColor(overlayColors[1], overlay[1])}, ${cssColor(overlayColors[2], overlay[2])})`);
    continue;
  }
  assert.match(expression, /^\w+\s*$/, `Unrecognized Spectrum color ${name}`);
  expected.set(property, `var(--spectrum-${kebab(expression.trim())})`);
}

const stylesheet = await readFile(new URL("../public/spectrum.css", import.meta.url), "utf8")
  .catch((error: unknown) => {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      assert.fail("Web Spectrum stylesheet is missing. The shipped web tokens cannot match Spectrum.swift.");
    }
    throw error;
  });

const actual = new Map<string, string>();
for (const [, property, value] of stylesheet.matchAll(/^\s*(--spectrum-[\w-]+):\s*([^;]+);/gm)) {
  assert.ok(!actual.has(property), `Duplicate web Spectrum token ${property}`);
  actual.set(property, value.trim());
}
assert.deepEqual(actual, expected, "Web Spectrum colors, opacities and dimensions must match Spectrum.swift");
console.log(`All ${expected.size} web Spectrum tokens match Spectrum.swift.`);
