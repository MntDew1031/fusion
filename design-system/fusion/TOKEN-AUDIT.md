# Fusion token and state audit

Updated November 10, 2026.

The audit checks shared Mac and web tokens, historical CSS debt, and explicit
status labels. Browser tests cover rendered accessibility and appearance.

## Authoritative sources

- `apps/macos/Sources/FusionMac/Support/Spectrum.swift` defines the shared
  colors, separator opacities, spacing, type sizes, radii, and metrics.
- `public/spectrum.css` exposes the shared values and their web semantic
  aliases. The token parity test compares every Spectrum value to Swift.
- The browser applies its system appearance through CSS. A parser-blocking
  script in the root layout applies a saved browser preference before paint.
- `src/app/manifest.ts` must use literal manifest colors because CSS custom
  properties are not valid Web App Manifest values.
- Canvas rendering may read computed custom properties and use explicit fallback
  values only when the canvas exists before runtime theme injection.

## Measured legacy debt

The deterministic audit applies non-increasing ceilings to the historical
stylesheet in `src/app/globals.css`.

| Literal family | 2026-08-18 ceiling | Disposition |
| --- | ---: | --- |
| Hex/RGB/HSL colors | 878 | Migrate feature-by-feature to semantic color or `color-mix()` variables. |
| Numeric radii | 306 | Consolidate interactive controls into control/card/panel tokens; circles and pills remain documented geometry. |
| Literal shadows | 110 | Keep functional inset/state indicators; move panel elevation to `--shadow-panel`. |
| Literal margin/padding/gap declarations | 1,471 | Preserve measured dense layouts, then adopt named 4/8/12/16 spacing tokens as each surface is touched. |

These are debt ceilings, not targets. The regression fails if any category grows.
New high-value surfaces (chat lifecycle, browser transport chrome, pane boundaries,
provider presentation, and production telemetry UI) are separately required to
contain no raw color literals.

## State meaning

- Native tool states always include a visible text label. Terminal receipts add
  a result and retry phrase; status never relies on green/red alone.
- Browser readiness includes `READY` or measured `INPUT` text. Degraded state
  changes text/tooltip and uses a double border in forced-colors mode.
- Execution timeline states include explicit Running, Approval, Failed, Denied,
  Stopped, Timeout, Reconnecting, or Complete text and an icon.
- Focus uses a 2 px system `Highlight` outline in forced-colors mode.

## Remaining release proof

The audit does not close physical or signed-in evidence. Fusion still requires
immutable-image captures at desktop, tablet, phone portrait/landscape, 200/400%
zoom, reduced motion, forced colors, keyboard-only navigation, and a screen
reader before Q7 is release-proven.
