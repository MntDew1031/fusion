#!/bin/bash
set -euo pipefail

app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$app_root/script/packaging_common.sh"
freeze_packaging_contract

scratch="$(/usr/bin/mktemp -d /private/tmp/fusion-language-service-packaging.XXXXXX)"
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
  local label="$1"
  shift
  if ("$@") >"$scratch/rejected.out" 2>&1; then
    printf 'Expected refusal: %s\n' "$label" >&2
    exit 1
  fi
  printf 'PASS refusal: %s\n' "$label"
}

expect_source_refusal_without_bundle() {
  local label="$1"
  local stage="$2"
  expect_failure "$label" assemble "$stage"
  [[ ! -e "$scratch/$stage/Fusion.app" && ! -L "$scratch/$stage/Fusion.app" ]] || {
    printf 'Refused source published a bundle: %s\n' "$label" >&2
    exit 1
  }
}

verifier="$app_root/script/verify_spotlight_candidate.sh"
assemble valid
valid="$scratch/valid/Fusion.app"
"$verifier" --bundle "$valid"
/usr/bin/cmp "$inputs/FusionLanguageServiceHelper" "$valid/Contents/Helpers/FusionLanguageServiceHelper"
/usr/bin/cmp "$inputs/Fusion.icns" "$valid/Contents/Resources/Fusion.icns"
sign_bundle_payload "$valid" -
"$verifier" --signed-bundle "$valid"
printf 'PASS: fixed language payload and terminal-language-outer ad hoc signing\n'

/bin/mv "$inputs/FusionLanguageServiceHelper" "$inputs/language.saved"
expect_source_refusal_without_bundle missing-language-source source-missing
/bin/mv "$inputs/language.saved" "$inputs/FusionLanguageServiceHelper"

/bin/mv "$inputs/FusionLanguageServiceHelper" "$inputs/language.saved"
/bin/ln -s "$inputs/language.saved" "$inputs/FusionLanguageServiceHelper"
expect_source_refusal_without_bundle symbolic-language-source source-symbolic
/bin/rm "$inputs/FusionLanguageServiceHelper"
/bin/mv "$inputs/language.saved" "$inputs/FusionLanguageServiceHelper"

/bin/mv "$inputs/FusionLanguageServiceHelper" "$inputs/language.saved"
: > "$inputs/FusionLanguageServiceHelper"
/bin/chmod 755 "$inputs/FusionLanguageServiceHelper"
expect_source_refusal_without_bundle empty-language-source source-empty
/bin/rm "$inputs/FusionLanguageServiceHelper"
/bin/mv "$inputs/language.saved" "$inputs/FusionLanguageServiceHelper"

/bin/chmod 644 "$inputs/FusionLanguageServiceHelper"
expect_source_refusal_without_bundle nonexecutable-language-source source-nonexecutable
/bin/chmod 755 "$inputs/FusionLanguageServiceHelper"

assemble bundled-missing
/bin/rm "$scratch/bundled-missing/Fusion.app/Contents/Helpers/FusionLanguageServiceHelper"
expect_failure bundled-missing-language-helper "$verifier" --bundle "$scratch/bundled-missing/Fusion.app"

assemble bundled-symbolic
/bin/rm "$scratch/bundled-symbolic/Fusion.app/Contents/Helpers/FusionLanguageServiceHelper"
/bin/ln -s /usr/bin/true "$scratch/bundled-symbolic/Fusion.app/Contents/Helpers/FusionLanguageServiceHelper"
expect_failure bundled-symbolic-language-helper "$verifier" --bundle "$scratch/bundled-symbolic/Fusion.app"

assemble bundled-nonexecutable
/bin/chmod 644 "$scratch/bundled-nonexecutable/Fusion.app/Contents/Helpers/FusionLanguageServiceHelper"
expect_failure bundled-nonexecutable-language-helper "$verifier" --bundle "$scratch/bundled-nonexecutable/Fusion.app"

assemble foreign-language-id
foreign="$scratch/foreign-language-id/Fusion.app"
sign_bundle_payload "$foreign" -
/usr/bin/codesign --force --sign - --identifier foreign.language-service "$foreign/Contents/Helpers/FusionLanguageServiceHelper"
/usr/bin/codesign --force --sign - --identifier "$FUSION_BUNDLE_IDENTIFIER" "$foreign"
expect_failure foreign-language-identifier "$verifier" --signed-bundle "$foreign"

assemble swapped-identifiers
swapped="$scratch/swapped-identifiers/Fusion.app"
sign_bundle_payload "$swapped" -
/usr/bin/codesign --force --sign - --identifier "$FUSION_BUNDLE_IDENTIFIER.language-service" "$swapped/Contents/Helpers/FusionTerminalBootstrap"
/usr/bin/codesign --force --sign - --identifier "$FUSION_BUNDLE_IDENTIFIER.terminal-bootstrap" "$swapped/Contents/Helpers/FusionLanguageServiceHelper"
/usr/bin/codesign --force --sign - --identifier "$FUSION_BUNDLE_IDENTIFIER" "$swapped"
expect_failure swapped-helper-identifiers "$verifier" --signed-bundle "$swapped"

/usr/bin/install -m 755 /usr/bin/false "$valid/Contents/Helpers/FusionLanguageServiceHelper"
/usr/bin/codesign --force --sign - --identifier "$FUSION_BUNDLE_IDENTIFIER.language-service" "$valid/Contents/Helpers/FusionLanguageServiceHelper"
expect_failure individually-resigned-language-replacement "$verifier" --signed-bundle "$valid"

printf 'Language-service packaging fixtures passed.\n'
