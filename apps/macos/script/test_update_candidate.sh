#!/bin/bash
# Disposable source-function fixtures; the production CLI has no path overrides.
set -euo pipefail
app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$app_root/script/packaging_common.sh"
source "$app_root/script/install_candidate.sh"
source "$app_root/script/update_candidate.sh"
scratch="$(/usr/bin/mktemp -d /private/tmp/fusion-update-tests.XXXXXX)"
printf 'Retained updater fixtures: %s\n' "$scratch"
compile_atomic_publication_helper "$scratch/atomic-publication" "$scratch/module-cache"

refused() {
  local label="$1"; shift
  if ( "$@" ) >"$scratch/$label.log" 2>&1; then
    printf 'Expected refusal: %s\n' "$label" >&2; exit 1
  fi
}

mkdir -m 700 "$scratch/download"
printf 'download bytes' > "$scratch/download/update.dmg"
sha="$(/usr/bin/shasum -a 256 "$scratch/download/update.dmg")"; sha="${sha%% *}"
updater_verify_download "$scratch/download" 14 "$sha"
refused wrong-size updater_verify_download "$scratch/download" 15 "$sha"
refused wrong-sha updater_verify_download "$scratch/download" 14 "$(printf '%064d' 0)"
chmod 755 "$scratch/download"
refused public-work updater_verify_download "$scratch/download" 14 "$sha"
chmod 700 "$scratch/download"
ln "$scratch/download/update.dmg" "$scratch/download/hardlink"
refused hardlink updater_verify_download "$scratch/download" 14 "$sha"
mkdir -m 700 "$scratch/link-download"
ln -s "$scratch/download/update.dmg" "$scratch/link-download/update.dmg"
refused symbolic-download updater_verify_download "$scratch/link-download" 14 "$sha"
refused invalid-target updater_target 1.2.3 0
refused oversized updater_verify_download "$scratch/download" 1073741825 "$sha"

# Native signed checks are explicit test seams. Metadata, bytes, publication,
# lock ownership, rollback identities, and installer ordering remain real.
updater_verify_signature() { [[ ! -f "$1/invalid-signature" ]] || packaging_fail 'fixture invalid signature'; }
updater_assess_notarization() { [[ ! -f "$1/not-notarized" ]] || packaging_fail 'fixture not notarized'; }
installer_designated_requirement() { cat "$1/requirement"; }
installer_verify_requirement() { [[ ! -f "$1/forged-requirement" ]]; }
installer_signature_identity() { /usr/bin/shasum -a 256 "$1/Contents/MacOS/FusionMac" | /usr/bin/cut -d ' ' -f 1; }
installer_verify_existing() { assert_real_directory_chain "$1"; }
installer_require_stopped() { [[ ! -f "$case_root/running" ]] || packaging_fail 'fixture is running'; }
updater_install_location() { assert_real_directory_chain "$(dirname "$FUSION_INSTALL_PATH")"; }
updater_compare_resources() { :; }
installer_private_root_guard() { [[ "$1" == "$case_root/paired-backup" ]] || packaging_fail 'wrong backup'; }
updater_verify_scoped_backup() {
  [[ "$1" == "$case_root/paired-backup" ]] || packaging_fail 'wrong post-swap backup'
  [[ "$(packaging_plist_value "$FUSION_INSTALL_PATH/Contents/Info.plist" CFBundleVersion)" == "$new_build" ]]
  printf 'profile-after-swap\n' >> "$case_root/events"
  [[ "${mode:-}" != post-swap-profile-failure ]] || packaging_fail 'fixture profile changed after swap'
}
installer_register() { printf 'register\n' >> "$case_root/events"; }
installer_prune_retained() {
  printf 'retention\n' >> "$case_root/events"
  [[ "${mode:-}" != retention-failure ]] || packaging_fail 'fixture retention failure'
}
updater_relaunch() {
  local build
  build="$(packaging_plist_value "$FUSION_INSTALL_PATH/Contents/Info.plist" CFBundleVersion)"
  printf 'launch-%s\n' "$build" >> "$case_root/events"
  [[ "${mode:-}" != launch-failure || "$build" != "$new_build" ]]
}
updater_trash_work() { printf 'trash-work\n' >> "$case_root/events"; }
updater_native() {
  case "$1" in
    --complete-work)
      [[ "$#" -eq 4 && "$2" == "$case_root/work" && "$3" == "$version" && "$4" == "$new_build" ]] || return 1
      [[ "$(packaging_plist_value "$FUSION_INSTALL_PATH/Contents/Info.plist" CFBundleVersion)" == "$new_build" ]] || return 1
      printf 'complete-work\n' >> "$case_root/events"
      ;;
    --clean-completed)
      [[ "$#" -eq 1 && ! -e "$case_root/Applications/.fusion-install.lock" ]] || return 1
      printf 'clean-completed\n' >> "$case_root/events"
      ;;
    *) return 1 ;;
  esac
}
eval "$(declare -f swap_validated_directories_atomically | /usr/bin/sed '1s/swap_validated_directories_atomically/fixture_real_swap/')"
swap_validated_directories_atomically() {
  fixture_real_swap "$@" || return
  if [[ "${mode:-}" == post-swap-failure && ! -e "$case_root/swap-completed" ]]; then
    /usr/bin/touch "$case_root/swap-completed"
    return 1
  fi
}

old_build="$FUSION_EXPECTED_BUILD"; new_build=$((old_build + 1)); version=9.0.0
fixture() {
  mode="$1"; case_root="$scratch/$mode"
  mkdir -p "$case_root/Applications/Fusion.app/Contents/Resources/Updater" "$case_root/work/Updater" "$case_root/paired-backup"
  chmod 700 "$case_root/work"
  FUSION_INSTALL_PATH="$case_root/Applications/Fusion.app"
  cp "$scratch/atomic-publication" "$FUSION_INSTALL_PATH/Contents/Resources/Updater/atomic-publication"
  local app
  for app in "$FUSION_INSTALL_PATH" "$case_root/work/Fusion.app"; do
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp "$app_root/Support/Info.plist" "$app/Contents/Info.plist"
    printf 'fixture-signing-requirement\n' > "$app/requirement"
    printf '#!/bin/sh\n' > "$app/Contents/MacOS/FusionMac"
    printf 'runtime\n' > "$app/Contents/Resources/fusion-native-runtime.cjs"
    printf 'icon\n' > "$app/Contents/Resources/Fusion.icns"
  done
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $new_build" "$case_root/work/Fusion.app/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$case_root/work/Fusion.app/Contents/Info.plist"
  printf 'new\n' >> "$case_root/work/Fusion.app/Contents/MacOS/FusionMac"
  updater_target "$version" "$new_build"
  installer_previous_identity=""
}

# Stage from a real mounted image. A decoy app behind the shortcut makes
# following the sibling link fail the updater's exactly-one-app check.
(
  fixture applications-shortcut
  work="$case_root/work"
  payload="$case_root/source"
  shortcut_target="$case_root/shortcut-target"
  /bin/mkdir -p "$payload" "$shortcut_target/Decoy.app"
  /bin/mv "$work/Fusion.app" "$payload/Fusion.app"
  printf 'outside the image\n' > "$shortcut_target/sentinel"
  /bin/ln -s "$shortcut_target" "$payload/Applications"
  /usr/bin/hdiutil create -fs HFS+ -format UDZO -volname Fusion-Shortcut-Test \
    -srcfolder "$payload" "$work/update.dmg" >/dev/null
  size="$(/usr/bin/stat -f '%z' "$work/update.dmg")"
  digest="$(/usr/bin/shasum -a 256 "$work/update.dmg")"

  updater_native() {
    [[ "$1" == --mount-active && "$2" == "$work/mount" ]] || return 2
    /sbin/mount | /usr/bin/grep -F " on $2 (" >/dev/null
  }
  updater_pin_resources() { :; }
  eval "$(declare -f updater_verify_candidate | /usr/bin/sed '1s/updater_verify_candidate/fixture_real_verify_candidate/')"
  updater_verify_candidate() {
    if [[ "$1" == "$work/mount/Fusion.app" ]]; then
      [[ -L "$work/mount/Applications" && "$(/usr/bin/readlink "$work/mount/Applications")" == "$shortcut_target" ]] ||
        packaging_fail "fixture image is missing the Applications symlink"
    fi
    fixture_real_verify_candidate "$@"
  }
  updater_verify "$work" "$version" "$new_build" "$size" "${digest%% *}"
  /usr/bin/diff -qr "$payload/Fusion.app" "$work/Fusion.app"
  [[ ! -e "$work/Applications" && ! -L "$work/Applications" && ! -e "$work/Decoy.app" ]]
  [[ "$(cat "$shortcut_target/sentinel")" == 'outside the image' ]]
  printf 'PASS updater stages only Fusion.app from an image with an Applications symlink\n'
)

fixture metadata
updater_verify_candidate "$case_root/work/Fusion.app" > "$case_root/valid.log"
refused old-build updater_verify_candidate "$FUSION_INSTALL_PATH"
printf 'other requirement\n' > "$case_root/work/Fusion.app/requirement"
refused different-requirement updater_verify_candidate "$case_root/work/Fusion.app"
printf 'fixture-signing-requirement\n' > "$case_root/work/Fusion.app/requirement"
touch "$case_root/work/Fusion.app/forged-requirement"
refused forged-equal-requirement updater_verify_candidate "$case_root/work/Fusion.app"
mv "$case_root/work/Fusion.app/forged-requirement" "$case_root/forged-marker"
touch "$case_root/work/Fusion.app/not-notarized"
refused missing-notarization updater_verify_candidate "$case_root/work/Fusion.app"

fixture changed-handoff-bundle
initial_identity="$(atomic_publication_identity "$scratch/atomic-publication" "$FUSION_INSTALL_PATH")"
refused changed-handoff-bundle updater_publish_locked "$case_root/work" "$version" "$new_build" "$case_root/paired-backup" '' '0:0'
[[ "$(atomic_publication_identity "$scratch/atomic-publication" "$FUSION_INSTALL_PATH")" == "$initial_identity" ]]
/usr/bin/grep -F 'installed application changed before updater handoff' "$scratch/changed-handoff-bundle.log" >/dev/null

for mode in success retention-failure launch-failure post-swap-failure post-swap-profile-failure; do
  fixture "$mode"
  old_identity="$(atomic_publication_identity "$scratch/atomic-publication" "$FUSION_INSTALL_PATH")"
  if (updater_publish_locked "$case_root/work" "$version" "$new_build" "$case_root/paired-backup" '') > "$case_root/result.log" 2>&1; then
    [[ "$mode" == success ]] || { cat "$case_root/result.log"; exit 1; }
    [[ "$(cat "$case_root/events")" == "$(printf 'profile-after-swap\nregister\nretention\ncomplete-work\nlaunch-%s\nclean-completed' "$new_build")" ]] || exit 1
    [[ "$(packaging_plist_value "$FUSION_INSTALL_PATH/Contents/Info.plist" CFBundleVersion)" == "$new_build" ]] || exit 1
  else
    [[ "$mode" != success ]] || { cat "$case_root/result.log"; exit 1; }
    [[ "$(atomic_publication_identity "$scratch/atomic-publication" "$FUSION_INSTALL_PATH")" == "$old_identity" ]] || { cat "$case_root/result.log"; exit 1; }
    [[ "$(tail -2 "$case_root/events")" == "$(printf 'launch-%s\ntrash-work' "$old_build")" ]] || exit 1
    if [[ "$mode" == retention-failure ]]; then
      ! /usr/bin/grep -q "launch-$new_build" "$case_root/events" || exit 1
    fi
    if [[ "$mode" == post-swap-profile-failure ]]; then
      [[ "$(cat "$case_root/events")" == "$(printf 'profile-after-swap\nlaunch-%s\ntrash-work' "$old_build")" ]] || exit 1
    fi
  fi
  [[ ! -e "$case_root/Applications/.fusion-install.lock" ]] || exit 1
  [[ -d "$case_root/paired-backup" ]] || exit 1
  [[ "$(find "$case_root/Applications" -path '*/payload.noindex/Fusion.app' | wc -l | tr -d ' ')" == 1 ]] || exit 1
 done

# A changed old or new identity must never be swapped by rollback.
fixture rollback-collision
installer_helper="$scratch/atomic-publication"
installer_lock="$case_root/Applications/.fusion-install.lock"; mkdir -m 700 "$installer_lock"
installer_lock_identity="$(atomic_publication_identity "$installer_helper" "$installer_lock")"
installer_stage="$case_root/work/Fusion.app"
installer_previous_identity='1:2'; installer_published_identity='1:3'
refused rollback-collision updater_rollback
[[ -d "$FUSION_INSTALL_PATH" && -d "$installer_stage" && -d "$installer_lock" ]] || exit 1
refused invalid-pid updater_wait_for_exit 999999
actual_old="$(atomic_publication_identity "$installer_helper" "$FUSION_INSTALL_PATH")"
actual_new="$(atomic_publication_identity "$installer_helper" "$installer_stage")"
refused helper-wrong-source swap_validated_directories_atomically "$installer_helper" "$installer_stage" "$FUSION_INSTALL_PATH" "$actual_old" '1:2'
[[ "$(atomic_publication_identity "$installer_helper" "$FUSION_INSTALL_PATH")" == "$actual_old" && "$(atomic_publication_identity "$installer_helper" "$installer_stage")" == "$actual_new" ]] || exit 1
status=0
(updater_detach() { return 1; }; updater_verify_cleanup 1) > "$scratch/detach-failure.log" 2>&1 || status=$?
[[ "$status" == 75 ]] || exit 1
printf 'PASS: download integrity, private paths, release/signing rejection, shared publication order, rollback, retained backups, and collision refusal.\n'
