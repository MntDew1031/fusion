#!/bin/bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/packaging_common.sh"

# Intercept only in this fixture. The staged artifact is checked with real codesign.
scratch="$(mktemp -d "${TMPDIR:-/private/tmp}/fusion-developer-id-flags.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
verify_terminal_bundle_payload() { :; }
verify_language_service_bundle_payload() { :; }
verify_app_icon_file() { :; }
verify_native_helper_signing_identities() { :; }
verify_developer_id_runtime_signature() { :; }
function /usr/bin/codesign {
  if [[ "$1" == --force ]]; then printf '%s\n' "$*" >> "$scratch/signatures"; fi
}

bundle="$scratch/Fusion.app"
sign_bundle_payload "$bundle" 0000000000000000000000000000000000000001
expected_paths=(
  "$bundle/Contents/Helpers/FusionTerminalBootstrap"
  "$bundle/Contents/Helpers/FusionLanguageServiceHelper"
  "$bundle"
)
index=0
while IFS= read -r line; do
  if [[ "$line" != *" --options runtime "* || "$line" != *" --timestamp "* ]]; then
    printf 'Missing hardened runtime or secure timestamp on %s\n' "${expected_paths[index]##*/}" >&2
    exit 1
  fi
  [[ "$line" != *" --deep "* && "$line" == *" ${expected_paths[index]}" ]]
  index=$((index + 1))
done < "$scratch/signatures"
[[ "$index" == 3 ]]
grep -F -- "--entitlements $packaging_app_root/Support/Browser.entitlements" "$scratch/signatures" >/dev/null
: > "$scratch/signatures"
sign_bundle_payload "$bundle" -
[[ "$(grep -c -- '--sign - ' "$scratch/signatures")" == 3 ]]
if grep -E ' --(options|timestamp)' "$scratch/signatures"; then
  printf 'Ad-hoc fixtures must retain their existing signing path\n' >&2
  exit 1
fi

mkdir -p "$bundle/Contents/Resources/Updater"
: > "$scratch/signatures"
sign_bundle_payload "$bundle" 0000000000000000000000000000000000000001
[[ "$(wc -l < "$scratch/signatures" | tr -d ' ')" == 5 ]]
grep -F -- "--options runtime --timestamp --identifier $FUSION_BUNDLE_IDENTIFIER.update-helper $bundle/Contents/Resources/Updater/update-helper" "$scratch/signatures" >/dev/null
[[ "$(sed -n '4p' "$scratch/signatures")" == *" $bundle/Contents/Resources/Updater/update-helper" ]]
[[ "$(sed -n '5p' "$scratch/signatures")" == *" $bundle" ]]

touch "$bundle/Contents/Resources/Updater/fusion-node" "$bundle/Contents/Resources/Updater/node-LICENSE"
: > "$scratch/signatures"
sign_bundle_payload "$bundle" 0000000000000000000000000000000000000001
[[ "$(wc -l < "$scratch/signatures" | tr -d ' ')" == 6 ]]
grep -Fx -- "--force --sign 0000000000000000000000000000000000000001 --options runtime --timestamp --identifier $FUSION_BUNDLE_IDENTIFIER.runtime-node --entitlements $packaging_app_root/Support/NodeRuntime.entitlements $bundle/Contents/Resources/Updater/fusion-node" "$scratch/signatures"
[[ "$(sed -n '5p' "$scratch/signatures")" == *" $bundle/Contents/Resources/Updater/fusion-node" ]]
[[ "$(sed -n '6p' "$scratch/signatures")" == *" $bundle" ]]
[[ "$(grep -c NodeRuntime.entitlements "$scratch/signatures")" == 1 ]]
printf 'Developer ID signing flags, inside-out order and ad-hoc fixture isolation passed.\n'
