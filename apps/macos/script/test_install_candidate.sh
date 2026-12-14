#!/bin/bash
set -euo pipefail
app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$app_root/script/packaging_common.sh"
source "$app_root/script/install_candidate.sh"
scratch="$(/usr/bin/mktemp -d /private/tmp/fusion-install-tests.XXXXXX)"
trap '[[ "$scratch" == /private/tmp/fusion-install-tests.* ]] && /usr/bin/trash "$scratch"' EXIT
helper="$scratch/atomic-publication"
compile_atomic_publication_helper "$helper" "$scratch/module-cache"

# Test seams replace signing/process/Spotlight interaction only. Real directory
# validation, bytes, ditto staging and Darwin atomic publication still execute.
# Signing fixtures use disposable ad hoc signatures only; no app opens or
# fixture paths point into /Applications.
installer_signature_identity() {
  [[ "${case_mode:-}" != signature-identity-failure ]] || return 1
  printf 'fixture-signature\n'
}
eval "$(declare -f installer_designated_requirement | /usr/bin/sed '1s/installer_designated_requirement/fixture_real_requirement/')"
installer_designated_requirement() {
  if [[ "$case_mode" == different-signing-requirement || "$case_mode" == migration-forged-* ]]; then
    fixture_real_requirement "$1"
  elif [[ -f "$1/fixture-requirement" ]]; then cat "$1/fixture-requirement"
  else printf 'fixture-requirement\n'; fi
}
if declare -F installer_verify_requirement >/dev/null; then
  eval "$(declare -f installer_verify_requirement | /usr/bin/sed '1s/installer_verify_requirement/fixture_real_verify_requirement/')"
fi
installer_verify_requirement() {
  if [[ "$case_mode" == migration-forged-* ]]; then
    fixture_real_verify_requirement "$1" "$2"
  elif [[ "$2" == fixture-requirement ]]; then
    [[ ! -e "$1/fixture-requirement" ]]
  else
    [[ "$(cat "$1/fixture-verified-requirement")" == "$2" ]] || return 1
    printf '%s\n' "$1" >> "$case_root/requirement-checks"
  fi
}
installer_payload_digest() {
  [[ "${case_mode:-}" != hash-failure ]] || return 1
  if [[ "${case_mode:-}" == malformed-hash ]]; then printf 'not-a-hash\n'; return 0; fi
  /usr/bin/shasum -a 256 "$1"
}
installer_verify_candidate() {
  assert_real_directory_chain "$1"
  verify_packaging_plist "$1/Contents/Info.plist"
  [[ -x "$1/Contents/MacOS/$FUSION_EXECUTABLE_NAME" && -s "$1/Contents/Resources/fusion-native-runtime.cjs" ]] || packaging_fail "fixture payload missing"
  verify_app_icon_file "$1/Contents/Resources/Fusion.icns"
  if [[ "${case_mode:-}" == staged-invalid && "$1" == *payload.noindex* ]]; then packaging_fail "fixture staged signature invalid"; fi
}
installer_verify_existing() {
  assert_real_directory_chain "$1"
  [[ "$(packaging_plist_value "$1/Contents/Info.plist" CFBundleIdentifier)" == "$FUSION_BUNDLE_IDENTIFIER" ]] || packaging_fail "fixture destination collision"
}
installer_require_stopped() {
  stop_checks=$((stop_checks + 1))
  [[ "${case_mode:-}" != running ]] || packaging_fail "fixture canonical app running"
  if [[ "${case_mode:-}" == migration-staged-change && "$stop_checks" -eq 2 ]]; then
    printf 'changed requirement\n' > "$installer_stage/fixture-requirement"
  fi
  if [[ "${case_mode:-}" == late-collision && "$stop_checks" -eq 2 ]]; then
    /bin/mv "$FUSION_INSTALL_PATH" "$case_root/untouched-old.app"
    /bin/mkdir "$FUSION_INSTALL_PATH"
    printf 'claim' > "$FUSION_INSTALL_PATH/claim"
  fi
  if [[ "${case_mode:-}" == changed-staged-source && "$stop_checks" -eq 2 ]]; then
    /bin/mv "$installer_stage" "$case_root/verified-stage.app"
    /usr/bin/ditto "$case_root/verified-stage.app" "$installer_stage"
  fi
  if [[ "${case_mode:-}" == changed-staged-bytes && "$stop_checks" -eq 2 ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 999' "$installer_stage/Contents/Info.plist"
  fi
}
installer_private_root_guard() {
  [[ "${case_mode:-}" != guard-reject ]] || packaging_fail "fixture private root shrank"
  if [[ -n "${1:-}" ]]; then printf "%s\n" "$1" > "$case_root/guard-paired"; fi
}
installer_register_and_verify() {
  [[ "${case_mode:-}" != installed-failure ]] || packaging_fail "fixture installed Spotlight check failed"
  printf '%s\n' "$FUSION_INSTALL_PATH" > "$case_root/registered"
  [[ "${1:-false}" == true ]] || printf 'launched\n' > "$case_root/launched"
}
installer_prune_retained() {
  [[ -f "$case_root/registered" ]] || packaging_fail "retention ran before installed verification"
  printf '%s\n%s\n' "${1:-}" "${2:-}" > "$case_root/retention"
}
new_case() {
  case_root="$scratch/$1"
  /bin/mkdir -p "$case_root/source" "$case_root/Applications"
  FUSION_INSTALL_PATH="$case_root/Applications/Fusion.app"
  [[ "$FUSION_INSTALL_PATH" == "$scratch/"* ]] || exit 1
  candidate="$case_root/source/Fusion.app"
  /bin/mkdir -p "$candidate/Contents/MacOS" "$candidate/Contents/Resources"
  /bin/cp "$app_root/Support/Info.plist" "$candidate/Contents/Info.plist"
  printf '#!/bin/sh\nexit 0\n' > "$candidate/Contents/MacOS/FusionMac"
  /bin/chmod 755 "$candidate/Contents/MacOS/FusionMac"
  printf 'new complete runtime\n' > "$candidate/Contents/Resources/fusion-native-runtime.cjs"
  /usr/bin/install -m 644 "$app_root/Support/Fusion.icns" "$candidate/Contents/Resources/Fusion.icns"
  case_mode="$1"; stop_checks=0; installer_stage=""
}
old_install() {
  /usr/bin/ditto "$candidate" "$FUSION_INSTALL_PATH"
  printf 'old runtime\n' > "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs"
}
expect_failure() {
  if (trap 'installer_report "$?"' EXIT; installer_publish "$candidate" "$helper") > "$case_root/output" 2>&1; then
    printf 'Expected installer failure: %s\n' "$case_mode" >&2; exit 1
  fi
}
assert_no_install() { [[ ! -e "$FUSION_INSTALL_PATH" && ! -L "$FUSION_INSTALL_PATH" ]] || exit 1; }

# The legacy fixture supplies only its expected digest. Positive fixtures
# model chain verification; forged requirements use the real verifier.
old_requirement='identifier "com.obsidian-raven.fusion.mac.app" and anchor apple generic and certificate leaf[subject.CN] = "Apple Distribution: Example Release (TEAMIDTODO)" and certificate 1[field.1.2.840.113635.100.6.2.1] /* exists */'
new_requirement='identifier "com.obsidian-raven.fusion.mac.app" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = "TEAMIDTODO"'
installer_legacy_distribution_requirement_sha256() {
  local digest
  digest="$(printf '%s' "$old_requirement" | /usr/bin/shasum -a 256)"
  printf '%s\n' "${digest%% *}"
}
migration_fixture() {
  new_case "$1"
  old_install
  printf '%s\n' "$old_requirement" > "$FUSION_INSTALL_PATH/fixture-requirement"
  printf '%s\n' "$old_requirement" > "$FUSION_INSTALL_PATH/fixture-verified-requirement"
  printf '%s\n' "$new_requirement" > "$candidate/fixture-requirement"
  printf '%s\n' "$new_requirement" > "$candidate/fixture-verified-requirement"
}
migration_fixture migration
if ! (installer_publish "$candidate" "$helper") > "$case_root/output" 2>&1; then
  cat "$case_root/output" >&2
  printf 'Expected Apple Distribution to Developer ID migration to succeed.\n' >&2
  exit 1
fi
[[ "$(cat "$FUSION_INSTALL_PATH/fixture-requirement")" == "$new_requirement" ]] || exit 1
[[ "$(cat "$case_root/requirement-checks")" == "$(printf '%s\n%s' "$FUSION_INSTALL_PATH" "$candidate")" ]] || exit 1
[[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" == 'new complete runtime' ]] || exit 1
# A subsequent release remains ordinary exact-requirement equality.
: > "$case_root/requirement-checks"
installer_publish "$candidate" "$helper" > "$case_root/output"
[[ "$(cat "$case_root/requirement-checks")" == "$(printf '%s\n%s' "$FUSION_INSTALL_PATH" "$candidate")" ]] || exit 1
printf 'PASS migration and subsequent exact equality\n'

for rejection in reverse wrong-team wrong-id adhoc unverified-old unverified-new staged-change; do
  migration_fixture "migration-$rejection"
  case "$rejection" in
    reverse)
      printf '%s\n' "$new_requirement" > "$FUSION_INSTALL_PATH/fixture-requirement"
      printf '%s\n' "$old_requirement" > "$candidate/fixture-requirement" ;;
    wrong-team) printf '%s\n' "${new_requirement/TEAMIDTODO/WRONGTEAM1}" > "$candidate/fixture-requirement" ;;
    wrong-id) printf '%s\n' "${new_requirement/com.obsidian-raven.fusion.mac.app/other.app}" > "$candidate/fixture-requirement" ;;
    adhoc) printf 'identifier "com.obsidian-raven.fusion.mac.app"\n' > "$candidate/fixture-requirement" ;;
    unverified-old) printf 'invalid chain\n' > "$FUSION_INSTALL_PATH/fixture-verified-requirement" ;;
    unverified-new) printf 'invalid chain\n' > "$candidate/fixture-verified-requirement" ;;
  esac
  expect_failure
  [[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" == 'old runtime' ]] || exit 1
  printf 'PASS rejected migration %s\n' "$rejection"
done

# An attacker can embed the expected DR text in an ad hoc signature, but cannot
# satisfy a fixed Apple certificate requirement. Exercise both real boundaries.
for forged in old new; do
  migration_fixture "migration-forged-$forged"
  /usr/bin/trash "$FUSION_INSTALL_PATH"/fixture-* "$candidate"/fixture-*
  /usr/bin/codesign --force --sign - -r "=designated => $old_requirement" "$FUSION_INSTALL_PATH"
  /usr/bin/codesign --force --sign - -r "=designated => $new_requirement" "$candidate"
  [[ "$(fixture_real_requirement "$FUSION_INSTALL_PATH")" == "$old_requirement" ]] || exit 1
  [[ "$(fixture_real_requirement "$candidate")" == "$new_requirement" ]] || exit 1
  if [[ "$forged" == old ]]; then forged_bundle="$FUSION_INSTALL_PATH"; forged_requirement="$old_requirement"
  else forged_bundle="$candidate"; forged_requirement="$new_requirement"; fi
  if fixture_real_verify_requirement "$forged_bundle" "$forged_requirement" > "$case_root/forged-output" 2>&1; then
    printf 'Accepted forged %s Apple requirement.\n' "$forged" >&2; exit 1
  fi
  expect_failure
  [[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" == 'old runtime' ]] || exit 1
  printf 'PASS rejected actual ad hoc %s requirement forgery\n' "$forged"
done

# Strict validation of a signature alone can accept forged matching DR text.
new_case migration-forged-equality
old_install
for bundle in "$FUSION_INSTALL_PATH" "$candidate"; do
  /usr/bin/codesign --force --sign - -r "=designated => $new_requirement" "$bundle"
  /usr/bin/codesign --verify --deep --strict "$bundle"
  [[ "$(fixture_real_requirement "$bundle")" == "$new_requirement" ]] || exit 1
done
expect_failure
/usr/bin/grep -q 'does not satisfy its designated requirement' "$case_root/output"
[[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" == 'old runtime' ]] || exit 1
printf 'PASS rejected forged exact equality\n'

/bin/bash "$app_root/script/install_candidate.sh" --help > "$scratch/help"
/usr/bin/grep -q /Applications/Fusion.app "$scratch/help"
new_case fresh
installer_publish "$candidate" "$helper" > "$case_root/output"
[[ "$(cat "$case_root/registered")" == "$FUSION_INSTALL_PATH" ]] || exit 1
[[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" == 'new complete runtime' ]] || exit 1
[[ -d "$candidate" ]] || exit 1
[[ -f "$case_root/launched" ]] || exit 1

new_case applications-shortcut
shortcut_target="$case_root/shortcut-target"
/bin/mkdir -p "$shortcut_target/Decoy.app"
printf 'outside the candidate\n' > "$shortcut_target/sentinel"
/bin/ln -s "$shortcut_target" "$case_root/source/Applications"
installer_publish "$candidate" "$helper" > "$case_root/output"
/usr/bin/diff -qr "$candidate" "$FUSION_INSTALL_PATH"
[[ ! -e "$case_root/Applications/Applications" && ! -L "$case_root/Applications/Applications" ]] || exit 1
[[ ! -e "$case_root/Applications/Decoy.app" ]] || exit 1
[[ "$(/usr/bin/readlink "$case_root/source/Applications")" == "$shortcut_target" ]] || exit 1
[[ "$(cat "$shortcut_target/sentinel")" == 'outside the candidate' ]] || exit 1
printf 'PASS manual installer copies only Fusion.app beside an Applications symlink\n'

new_case deferred-launch
installer_publish "$candidate" "$helper" true > "$case_root/output"
[[ "$(cat "$case_root/registered")" == "$FUSION_INSTALL_PATH" ]] || exit 1
if [[ -e "$case_root/launched" ]]; then
  printf 'Deferred installer unexpectedly launched the app.\n' >&2
  exit 1
fi
[[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" == 'new complete runtime' ]] || exit 1

new_case replace
old_install
installer_publish "$candidate" "$helper" > "$case_root/output"
[[ "$(cat "$installer_stage/Contents/Resources/fusion-native-runtime.cjs")" == 'old runtime' ]] || exit 1
[[ "$(head -n 1 "$case_root/retention")" == "$installer_stage" ]] || exit 1
[[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" == 'new complete runtime' ]] || exit 1
[[ "$installer_stage" == "$case_root/Applications/.fusion-install."*/payload.noindex/Fusion.app ]] || exit 1

new_case paired-backup
old_install
installer_publish "$candidate" "$helper" true "$scratch/fixture pair" > "$case_root/output"
[[ "$(cat "$case_root/guard-paired")" == "$scratch/fixture pair" ]] || exit 1
[[ "$(cat "$installer_stage/Contents/Resources/fusion-native-runtime.cjs")" == 'old runtime' ]] || exit 1

new_case guard-reject
old_install
expect_failure
/usr/bin/grep -q 'fixture private root shrank' "$case_root/output"
[[ ! -e "$case_root/retention" ]] || exit 1
[[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" == 'old runtime' ]] || exit 1

# Both fixtures have valid signatures. Their designated requirements differ.
new_case different-signing-requirement
old_install
/usr/bin/codesign --force --sign - -r '=designated => identifier "com.obsidian-raven.fusion.mac.app"' "$FUSION_INSTALL_PATH"
/usr/bin/codesign --force --sign - -r '=designated => identifier "com.obsidian-raven.fusion.mac.app" and info[CFBundleName] exists' "$candidate"
/usr/bin/codesign --verify --strict "$FUSION_INSTALL_PATH"
/usr/bin/codesign --verify --strict "$candidate"
expect_failure
/usr/bin/grep -q "candidate designated requirement differs" "$case_root/output"
[[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" == 'old runtime' ]] || exit 1

new_case running
old_install
expect_failure
[[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" == 'old runtime' ]] || exit 1
new_case same-path
old_install
candidate="$FUSION_INSTALL_PATH"
expect_failure
new_case symbolic-source
/bin/mv "$candidate" "$case_root/original.app"
/bin/ln -s "$case_root/original.app" "$candidate"
expect_failure
assert_no_install
new_case symbolic-destination
/bin/ln -s "$candidate" "$FUSION_INSTALL_PATH"
expect_failure
[[ -L "$FUSION_INSTALL_PATH" ]] || exit 1
new_case wrong-version
/usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 999' "$candidate/Contents/Info.plist"
expect_failure
assert_no_install
new_case destination-collision
/bin/mkdir -p "$FUSION_INSTALL_PATH/Contents"
/bin/cp "$candidate/Contents/Info.plist" "$FUSION_INSTALL_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier other.app' "$FUSION_INSTALL_PATH/Contents/Info.plist"
expect_failure
[[ "$(packaging_plist_value "$FUSION_INSTALL_PATH/Contents/Info.plist" CFBundleIdentifier)" == other.app ]] || exit 1
new_case late-collision
old_install
expect_failure
[[ "$(cat "$FUSION_INSTALL_PATH/claim")" == claim ]] || exit 1
[[ "$(cat "$case_root/untouched-old.app/Contents/Resources/fusion-native-runtime.cjs")" == 'old runtime' ]] || exit 1
new_case staged-invalid
old_install
expect_failure
[[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" == 'old runtime' ]] || exit 1
new_case changed-staged-source
old_install
expect_failure
if [[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" != 'old runtime' ]]; then
  printf 'Changed stage replaced the canonical fixture before refusal.\n' >&2
  exit 1
fi
/usr/bin/grep -F 'source changed after validation' "$case_root/output" >/dev/null
new_case changed-staged-bytes
old_install
expect_failure
if [[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" != 'old runtime' ]]; then
  printf 'Changed stage bytes reached the canonical fixture before refusal.\n' >&2
  exit 1
fi
new_case hash-failure
expect_failure
assert_no_install
new_case malformed-hash
expect_failure
assert_no_install
new_case signature-identity-failure
expect_failure
assert_no_install
new_case locked
/bin/mkdir "$case_root/Applications/.fusion-install.lock"
expect_failure
assert_no_install
[[ -d "$case_root/Applications/.fusion-install.lock" ]] || exit 1
new_case installed-failure
old_install
expect_failure
[[ "$(cat "$FUSION_INSTALL_PATH/Contents/Resources/fusion-native-runtime.cjs")" == 'new complete runtime' ]] || exit 1
[[ ! -e "$case_root/retention" ]] || exit 1
retained="$(/usr/bin/sed -n 's/^Retained staging \/ displaced bundle: //p' "$case_root/output")"
[[ "$retained" == "$case_root/Applications/.fusion-install."*/payload.noindex/Fusion.app ]] || exit 1
[[ "$(cat "$retained/Contents/Resources/fusion-native-runtime.cjs")" == 'old runtime' ]] || exit 1
# Exercise the production post-publication branch with only external operations
# replaced. The full publication cases above retain their existing broad seam.
(
  source "$app_root/script/install_candidate.sh"
  installer_register() { printf 'registered\n' >> "$scratch/postpublication-events"; }
  installer_verify_installed_launch() { printf 'launched\n' >> "$scratch/postpublication-events"; }
  installer_verify_candidate() {
    [[ "$1" == "$FUSION_INSTALL_PATH" ]] || exit 1
    printf 'signed-bundle-verified\n' >> "$scratch/postpublication-events"
  }
  installer_register_and_verify
  [[ "$(cat "$scratch/postpublication-events")" == $'registered\nlaunched' ]] || exit 1
  : > "$scratch/postpublication-events"
  installer_register_and_verify true
  [[ "$(cat "$scratch/postpublication-events")" == $'registered\nsigned-bundle-verified' ]] || exit 1
  installer_verify_candidate() { packaging_fail "fixture deferred installed signature invalid"; }
  if (installer_register_and_verify true) > "$scratch/deferred-invalid-output" 2>&1; then
    printf 'Deferred verification accepted an invalid installed signature.\n' >&2; exit 1
  fi
)

# Parse the actual CLI in fresh shells with publication replaced. The helper is
# disposable; no canonical path is inspected. Environment cannot enable deferral.
for choice in default deferred paired-backup; do
  /bin/bash -c '
    set -euo pipefail
    source "$1/script/install_candidate.sh"
    installer_publish() { printf "%s\n" "$3" "$4"; }
    FUSION_DEFER_LAUNCH=true
    if [[ "$3" == deferred ]]; then
      installer_main --candidate "$2" --defer-launch
    elif [[ "$3" == paired-backup ]]; then
      installer_main --candidate "$2" --defer-launch --paired-backup "$2 paired"
    else
      installer_main --candidate "$2"
    fi
  ' cli-fixture "$app_root" "$candidate" "$choice" > "$scratch/cli-$choice"
done
[[ "$(cat "$scratch/cli-default")" == false ]] || exit 1
[[ "$(cat "$scratch/cli-deferred")" == true ]] || exit 1
[[ "$(cat "$scratch/cli-paired-backup")" == "$(printf 'true\n%s paired' "$candidate")" ]] || exit 1
if (installer_main --candidate "$candidate" --paired-backup relative) > "$scratch/cli-bad-pair" 2>&1; then
  printf 'Installer accepted a relative backup path.\n' >&2; exit 1
else
  [[ "$?" -eq 64 ]] || exit 1
fi
if (installer_main --candidate "$candidate" --unknown) > "$scratch/cli-invalid" 2>&1; then
  printf 'Installer accepted an unknown CLI option.\n' >&2; exit 1
else
  [[ "$?" -eq 64 ]] || exit 1
fi
printf 'Installer tests passed: 18 existing disposable cases, 12 signing continuity checks, 3 post-publication checks, 5 CLI checks plus help; no installed app or Spotlight actions.\n'
