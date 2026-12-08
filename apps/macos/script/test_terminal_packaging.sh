#!/bin/bash
set -euo pipefail
app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$app_root/script/packaging_common.sh"
freeze_packaging_contract
scratch="$(/usr/bin/mktemp -d /private/tmp/fusion-terminal-packaging.XXXXXX)"
trap '/bin/rm -rf "$scratch"' EXIT
inputs="$scratch/inputs"
/bin/mkdir "$inputs" "$inputs/SwiftTerm_SwiftTerm.bundle" "$inputs/SwiftTerm_SwiftTerm.bundle/Contents" "$inputs/SwiftTerm_SwiftTerm.bundle/Contents/Resources"
/usr/bin/install -m 755 /usr/bin/true "$inputs/FusionMac"
/usr/bin/install -m 755 /usr/bin/true "$inputs/FusionTerminalBootstrap"
/usr/bin/install -m 755 /usr/bin/true "$inputs/FusionLanguageServiceHelper"
printf 'fixture runtime\n' > "$inputs/runtime.cjs"
printf 'fixture compiled shader\n' > "$inputs/SwiftTerm_SwiftTerm.bundle/Contents/Resources/default.metallib"
/usr/bin/install -m 644 "$app_root/TerminalSpike/renderer/.build-deps/SwiftTerm/Sources/SwiftTerm/Apple/Metal/Shaders.metal" "$inputs/Shaders.metal"
/usr/bin/install -m 644 "$app_root/Support/Info.plist" "$inputs/Info.plist"
/usr/bin/install -m 644 "$app_root/TerminalSpike/renderer/Policy/LICENSE" "$inputs/LICENSE"
/usr/bin/install -m 644 "$app_root/Support/Fusion.icns" "$inputs/Fusion.icns"
assemble() {
  /bin/mkdir "$scratch/$1"
  assemble_bundle_payload "$scratch/$1/Fusion.app" "$inputs/FusionMac" "$inputs/runtime.cjs" "$inputs/Info.plist" \
    "$inputs/FusionTerminalBootstrap" "$inputs/SwiftTerm_SwiftTerm.bundle" "$inputs/Shaders.metal" "$inputs/LICENSE" "$inputs/FusionLanguageServiceHelper" \
    "$inputs/Fusion.icns"
}
expect_failure() {
  local label="$1"; shift
  if ("$@") >"$scratch/rejected.out" 2>&1; then
    printf 'Expected refusal: %s\n' "$label" >&2; exit 1
  fi
  printf 'PASS refusal: %s\n' "$label"
}
verifier="$app_root/script/verify_spotlight_candidate.sh"
assemble valid
valid="$scratch/valid/Fusion.app"
"$verifier" --bundle "$valid"
/usr/bin/cmp "$inputs/FusionTerminalBootstrap" "$valid/Contents/Helpers/FusionTerminalBootstrap"
/usr/bin/cmp "$inputs/Shaders.metal" "$valid/Contents/Resources/SwiftTerm_SwiftTerm.bundle/Shaders.metal"
/usr/bin/cmp "$inputs/SwiftTerm_SwiftTerm.bundle/Contents/Resources/default.metallib" "$valid/Contents/Resources/SwiftTerm_SwiftTerm.bundle/default.metallib"
/usr/bin/cmp "$inputs/LICENSE" "$valid/Contents/Resources/Licenses/SwiftTerm-LICENSE.txt"
/usr/bin/cmp "$inputs/Fusion.icns" "$valid/Contents/Resources/Fusion.icns"
sign_bundle_payload "$valid" -
"$verifier" --signed-bundle "$valid"
printf 'PASS: fixed payload and nested-before-outer ad hoc signing\n'
expect_failure existing-destination assemble_bundle_payload "$valid" "$inputs/FusionMac" "$inputs/runtime.cjs" "$inputs/Info.plist" \
  "$inputs/FusionTerminalBootstrap" "$inputs/SwiftTerm_SwiftTerm.bundle" "$inputs/Shaders.metal" "$inputs/LICENSE" "$inputs/FusionLanguageServiceHelper" \
  "$inputs/Fusion.icns"
/bin/mv "$inputs/FusionTerminalBootstrap" "$inputs/helper.saved"
expect_failure missing-helper assemble missing
/bin/ln -s "$inputs/helper.saved" "$inputs/FusionTerminalBootstrap"
expect_failure symbolic-helper assemble symbolic
/bin/rm "$inputs/FusionTerminalBootstrap"
/bin/mv "$inputs/helper.saved" "$inputs/FusionTerminalBootstrap"
/bin/mv "$inputs/SwiftTerm_SwiftTerm.bundle/Contents/Resources/default.metallib" "$inputs/compiled.saved"
/bin/ln -s /usr/bin/true "$inputs/SwiftTerm_SwiftTerm.bundle/Contents/Resources/default.metallib"
expect_failure symbolic-resource assemble linked-resource
/bin/rm "$inputs/SwiftTerm_SwiftTerm.bundle/Contents/Resources/default.metallib"
/bin/mv "$inputs/compiled.saved" "$inputs/SwiftTerm_SwiftTerm.bundle/Contents/Resources/default.metallib"
/bin/mv "$inputs/Shaders.metal" "$inputs/shader.saved"
expect_failure missing-shader assemble missing-shader
/bin/mv "$inputs/shader.saved" "$inputs/Shaders.metal"
/bin/mv "$inputs/SwiftTerm_SwiftTerm.bundle/Contents/Resources/default.metallib" "$inputs/compiled.saved"
assemble source-fallback
fallback="$scratch/source-fallback/Fusion.app"
[[ -f "$fallback/Contents/Resources/SwiftTerm_SwiftTerm.bundle/Shaders.metal" ]] || exit 1
[[ ! -e "$fallback/Contents/Resources/SwiftTerm_SwiftTerm.bundle/default.metallib" ]] || exit 1
sign_bundle_payload "$fallback" -
"$verifier" --signed-bundle "$fallback"
/bin/mv "$inputs/compiled.saved" "$inputs/SwiftTerm_SwiftTerm.bundle/Contents/Resources/default.metallib"
printf 'changed' >> "$inputs/LICENSE"
expect_failure incomplete-license assemble bad-license
/usr/bin/install -m 644 "$app_root/TerminalSpike/renderer/Policy/LICENSE" "$inputs/LICENSE"
assemble resource-tamper
printf 'changed' >> "$scratch/resource-tamper/Fusion.app/Contents/Resources/Licenses/SwiftTerm-LICENSE.txt"
expect_failure bundled-license-tamper "$verifier" --bundle "$scratch/resource-tamper/Fusion.app"
assemble compiled-resource-tamper
compiled_tamper="$scratch/compiled-resource-tamper/Fusion.app"
sign_bundle_payload "$compiled_tamper" -
printf 'changed' >> "$compiled_tamper/Contents/Resources/SwiftTerm_SwiftTerm.bundle/default.metallib"
expect_failure bundled-compiled-shader-tamper "$verifier" --signed-bundle "$compiled_tamper"
assemble wrong-id
wrong="$scratch/wrong-id/Fusion.app"
sign_bundle_payload "$wrong" -
/usr/bin/codesign --force --sign - --identifier foreign.helper "$wrong/Contents/Helpers/FusionTerminalBootstrap"
/usr/bin/codesign --force --sign - --identifier "$FUSION_BUNDLE_IDENTIFIER" "$wrong"
expect_failure independently-valid-foreign-helper "$verifier" --signed-bundle "$wrong"
# Replacing and independently re-signing the fixed-name helper must still break
# the containing app seal. No fixture invokes a helper or touches user apps.
/usr/bin/install -m 755 /usr/bin/false "$valid/Contents/Helpers/FusionTerminalBootstrap"
/usr/bin/codesign --force --sign - --identifier "$FUSION_BUNDLE_IDENTIFIER.terminal-bootstrap" "$valid/Contents/Helpers/FusionTerminalBootstrap"
expect_failure replaced-valid-helper "$verifier" --signed-bundle "$valid"
printf 'Terminal packaging fixtures passed.\n'
