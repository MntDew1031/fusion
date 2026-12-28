#!/bin/bash
# Production paths are fixed in updater_main. Functions are sourceable by fixtures.

# Failure phases are assigned at operation boundaries, never inferred from logs.
# Restore the caller's phase after success so a later publication error cannot
# accidentally inherit the last successful signature or profile check.
updater_with_reason() {
  local previous="${updater_failure_reason:-unknown}" reason="$1"
  shift
  updater_failure_reason="$reason"
  "$@"
  local status=$?
  [[ "$status" -eq 0 ]] || return "$status"
  updater_failure_reason="$previous"
}

updater_record_failure() {
  [[ "${updater_attempt:-}" =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || return 1
  # A missing or unsafe helper cannot safely write a result. The controller's
  # pending attempt still allows it to report an interrupted update next launch.
  updater_result_native --write-result "$updater_attempt" "${updater_failure_reason:-unknown}"
}

updater_result_native() {
  # The native handoff pins cwd to the verified old resources before exec.
  # Keep using that helper even if the installed path changes or is swapped.
  local helper="${updater_result_helper:-${updater_tools_root:-}/update-helper}"
  (updater_regular_file "$helper" && [[ -x "$helper" ]] &&
    verify_fusion_developer_id_signature "$helper") || return 1
  "$helper" "$@"
}

updater_handoff_failure() {
  local status="$1"
  trap - EXIT
  # The full apply cleanup replaces this trap. Reaching this one means setup
  # never finished, including Bash 3's zero exit for a missing source file.
  [[ "$status" -ne 0 ]] || status=1
  updater_record_failure || printf 'Could not persist updater result.\n' >&2
  exit "$status"
}

updater_private_directory() {
  assert_real_directory_chain "$1"
  [[ "$(/usr/bin/stat -f '%u:%Lp' "$1")" == "$(/usr/bin/id -u):700" ]] || packaging_fail "updater directory must be owned and mode 0700"
}

updater_regular_file() {
  [[ -f "$1" && ! -L "$1" && "$(/usr/bin/stat -f '%u:%l' "$1")" == "$(/usr/bin/id -u):1" ]] ||
    packaging_fail "updater file must be owned, regular, and single-link"
}

updater_use_bundle_tools() {
  updater_tools_root="$1/Contents/Resources/Updater"
  installer_helper="$updater_tools_root/atomic-publication"
}

updater_native() {
  "$updater_tools_root/update-helper" "$@"
}

updater_prerequisites() {
  updater_regular_file "$updater_tools_root/update-helper"
  [[ -x "$updater_tools_root/update-helper" ]] ||
    packaging_fail "precompiled update helper is unavailable; install manually"
}

# Bind after sourcing the shared publisher, so its manual-install Python entry
# points remain intact while the automatic updater calls the pinned helper.
updater_bind_native_preservation() {
  installer_private_root_guard() {
    if [[ -n "${1:-}" ]]; then set -- --paired-backup "$1"; else set --; fi
    updater_with_reason profile updater_native --guard \
      --home "$HOME" --backups "$HOME/Fusion-Recovery-Backups.noindex" \
      --build "$FUSION_EXPECTED_BUILD" --retire-legacy "$@" || packaging_fail "private-root preservation check failed"
  }
  installer_prune_retained() {
    local displaced="${1:-}" paired="${2:-}"
    set -- --applications "$(/usr/bin/dirname "$FUSION_INSTALL_PATH")" \
      --backups "$HOME/Fusion-Recovery-Backups.noindex" --build "$FUSION_EXPECTED_BUILD"
    [[ -z "$displaced" ]] || set -- "$@" --displaced "$(/usr/bin/dirname "$(/usr/bin/dirname "$displaced")")"
    [[ -z "$paired" ]] || set -- "$@" --paired-backup "$paired"
    updater_with_reason replacement updater_native --retention "$@" || packaging_fail "installed app verified but retention did not complete"
  }
}

updater_verify_scoped_backup() {
  [[ "$(/usr/bin/stat -f '%d:%i' "$1")" == "$updater_backup_identity" ]] || packaging_fail "current paired backup identity changed"
  updater_native --guard --check-scoped --home "$HOME" --backups "$HOME/Fusion-Recovery-Backups.noindex" \
    --build "$FUSION_EXPECTED_BUILD" --paired-backup "$1"
}

updater_target() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$2" =~ ^[1-9][0-9]{0,8}$ ]] || packaging_fail "invalid update version or build"
  FUSION_EXPECTED_VERSION="$1"
  FUSION_EXPECTED_BUILD="$2"
}

updater_install_location() {
  local parent previous_reason="${updater_failure_reason:-unknown}"
  parent="$(/usr/bin/dirname "$FUSION_INSTALL_PATH")"
  updater_failure_reason=location
  assert_real_directory_chain "$parent"
  updater_failure_reason=permission
  [[ -w "$parent" ]] || packaging_fail "Applications is not writable; install this release manually"
  [[ "$(/usr/bin/stat -f '%u' "$parent")" == 0 || "$(/usr/bin/stat -f '%u' "$parent")" == "$(/usr/bin/id -u)" ]] ||
    packaging_fail "Applications has an unexpected owner"
  updater_with_reason signature installer_verify_existing "$FUSION_INSTALL_PATH"
  [[ "$(/usr/bin/stat -f '%u' "$FUSION_INSTALL_PATH")" == "$(/usr/bin/id -u)" && -w "$FUSION_INSTALL_PATH" ]] ||
    packaging_fail "Fusion is not owned and writable; install this release manually"
  updater_native --check-install-permission || packaging_fail "Fusion cannot be replaced with current filesystem permissions"
  updater_failure_reason="$previous_reason"
}

updater_verify_candidate() {
  local previous_reason="${updater_failure_reason:-unknown}"
  updater_failure_reason=staged
  local candidate="$1" installed_requirement candidate_requirement old_build continuity_installed="$FUSION_INSTALL_PATH"
  assert_real_directory_chain "$candidate"
  verify_packaging_plist "$candidate/Contents/Info.plist"
  old_build="$(packaging_plist_value "$FUSION_INSTALL_PATH/Contents/Info.plist" CFBundleVersion)"
  # After publication the old release is retained at installer_stage.
  if [[ -n "${installer_previous_identity:-}" && "${candidate}" == "$FUSION_INSTALL_PATH" ]]; then
    continuity_installed="$installer_stage"
    old_build="$(packaging_plist_value "$installer_stage/Contents/Info.plist" CFBundleVersion)"
  fi
  [[ "$old_build" =~ ^[1-9][0-9]{0,8}$ && "$FUSION_EXPECTED_BUILD" -gt "$old_build" ]] || packaging_fail "update build must be strictly newer"
  updater_failure_reason=signature
  updater_verify_signature "$candidate"
  installed_requirement="$(installer_designated_requirement "$continuity_installed")" || packaging_fail "installed requirement unavailable"
  candidate_requirement="$(installer_designated_requirement "$candidate")" || packaging_fail "update requirement unavailable"
  [[ "$installed_requirement" == "$candidate_requirement" ]] || packaging_fail "automatic updates require exact designated requirement equality"
  installer_verify_signing_continuity "$continuity_installed" "$candidate" "$installed_requirement" "$candidate_requirement" equal-only
  updater_assess_notarization "$candidate"
  updater_failure_reason="$previous_reason"
}

updater_verify_signature() {
  verify_fusion_developer_id_signature "$1" deep
}

updater_assess_notarization() {
  local candidate="$1" ticket_pid gatekeeper_pid distribution_pid failed=0
  # Each check reads the same unchanged candidate. Join every child before
  # success or before the caller can detach or discard the candidate.
  (updater_native --verify-ticket "$candidate" ||
    packaging_fail "update stapled ticket does not cover this release"
  ) & ticket_pid=$!
  (
    assessment="$(/usr/sbin/spctl --assess --type execute --verbose=4 "$candidate" 2>&1)" || packaging_fail "update Gatekeeper assessment failed"
    exact_path_in_lines 'source=Notarized Developer ID' "$assessment" || packaging_fail "update is not Notarized Developer ID"
  ) & gatekeeper_pid=$!
  # On macOS 14+, this fails a notarized app when its ticket is not stapled.
  (/usr/bin/syspolicy_check distribution "$candidate" ||
    packaging_fail "update distribution or stapled ticket check failed"
  ) & distribution_pid=$!
  wait "$ticket_pid" || failed=1
  wait "$gatekeeper_pid" || failed=1
  wait "$distribution_pid" || failed=1
  [[ "$failed" -eq 0 ]] || packaging_fail "update notarization checks failed"
}

updater_verify_download() {
  local work="$1" size="$2" sha="$3" actual
  updater_private_directory "$work"
  [[ "$size" =~ ^[1-9][0-9]{0,11}$ && "$sha" =~ ^[a-fA-F0-9]{64}$ ]] || packaging_fail "invalid update digest or size"
  [[ "$size" -le 1073741824 ]] || packaging_fail "update download exceeds the 1 GiB limit"
  updater_regular_file "$work/update.dmg"
  [[ "$(/usr/bin/stat -f '%z' "$work/update.dmg")" == "$size" ]] || packaging_fail "download size differs from release metadata"
  actual="$(/usr/bin/shasum -a 256 "$work/update.dmg")" || packaging_fail "cannot hash update download"
  [[ "${actual%% *}" == "$(printf '%s' "$sha" | /usr/bin/tr 'A-F' 'a-f')" ]] || packaging_fail "download digest differs from release metadata"
}

updater_compare_resources() {
  updater_native --compare-resources "$1" "$2" ||
    packaging_fail "pinned updater resources differ from the signed installed release"
}

updater_pin_resources() {
  local work="$1" trusted="$FUSION_INSTALL_PATH/Contents/Resources/Updater"
  assert_real_directory_chain "$trusted"
  assert_new_path "$work/Updater"
  /usr/bin/ditto "$trusted" "$work/Updater" || packaging_fail "could not pin updater resources"
  updater_compare_resources "$trusted" "$work/Updater"
}

updater_detach() {
  if [[ -n "${updater_mount:-}" ]]; then
    local state
    if updater_native --mount-active "$updater_mount"; then
      /usr/bin/hdiutil detach "$updater_mount" || return 1
    else
      state=$?
      [[ "$state" -eq 1 ]] || return 1
    fi
    updater_mount=""
  fi
}

updater_trash_work() {
  [[ "${updater_tools_ready:-true}" == true ]] || return 1
  [[ -z "${updater_work:-}" ]] || updater_native --trash-work "$updater_work"
}

updater_verify_cleanup() {
  local status="$1"
  if ! updater_detach; then
    printf 'Update volume could not detach; staging retained for inspection.\n' >&2
    exit 75
  fi
  [[ "$status" -ne 0 ]] || return 0
  updater_trash_work || printf 'Could not discard update staging.\n' >&2
  # Keep this closed protocol in sync with NativeUpdateController.VerificationFailure.
  case "${updater_failure_reason:-unknown}" in
    staged) exit 81 ;;
    download) exit 82 ;;
    diskImage) exit 83 ;;
    signature) exit 84 ;;
    *) exit 1 ;;
  esac
}

updater_verify() {
  local work="$1" version="$2" build="$3" size="$4" sha="$5" apps
  updater_work="$work"
  updater_mount=""
  trap 'updater_verify_cleanup "$?"' EXIT
  updater_failure_reason=staged
  updater_target "$version" "$build"
  updater_install_location
  updater_failure_reason=download
  updater_verify_download "$work" "$size" "$sha"
  updater_failure_reason=staged
  assert_new_path "$work/mount"
  /bin/mkdir -m 700 "$work/mount"
  updater_mount="$work/mount"
  updater_failure_reason=diskImage
  /usr/bin/hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$updater_mount" "$work/update.dmg" >/dev/null ||
    packaging_fail "could not mount update read-only"
  updater_failure_reason=staged
  apps="$(/usr/bin/find "$updater_mount" -name '*.app' -prune -print)" || packaging_fail "cannot inspect update volume"
  [[ "$apps" == "$updater_mount/Fusion.app" && ! -L "$apps" ]] || packaging_fail "update volume must contain exactly one Fusion.app"
  updater_verify_candidate "$apps"
  assert_new_path "$work/Fusion.app"
  /usr/bin/ditto "$apps" "$work/Fusion.app" || packaging_fail "could not stage update"
  updater_verify_candidate "$work/Fusion.app"
  [[ "$(installer_fingerprint "$apps")" == "$(installer_fingerprint "$work/Fusion.app")" ]] || packaging_fail "staged update fingerprint changed"
  updater_detach || packaging_fail "could not detach update volume"
  updater_pin_resources "$work"
  printf 'Update verified: %s (%s)\n' "$version" "$build"
}

updater_wait_for_exit() {
  local pid="$1" record initial count=0
  [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]] || packaging_fail "invalid Fusion PID"
  initial="$(/bin/ps -p "$pid" -o uid= -o lstart= -o comm= 2>&1)" || {
    [[ -z "$initial" ]] || packaging_fail "cannot inspect terminating Fusion"
    installer_require_stopped
    return
  }
  [[ "$(/bin/ps -p "$pid" -o uid= | /usr/bin/tr -d ' ')" == "$(/usr/bin/id -u)" &&
      "$(/bin/ps -p "$pid" -o comm=)" == "$FUSION_INSTALL_PATH/Contents/MacOS/$FUSION_EXECUTABLE_NAME" ]] ||
    packaging_fail "termination PID is not the owned canonical Fusion process"
  while [[ "$count" -lt 60 ]]; do
    if ! record="$(/bin/ps -p "$pid" -o uid= -o lstart= -o comm= 2>&1)"; then
      [[ -z "$record" ]] || packaging_fail "cannot inspect terminating Fusion"
      installer_require_stopped
      return
    fi
    [[ "$record" == "$initial" ]] || packaging_fail "termination PID identity changed"
    /bin/sleep 1
    count=$((count + 1))
  done
  packaging_fail "Fusion did not finish quitting; update retained"
}

updater_release_profile_locks() {
  local fd
  for fd in ${updater_lock_fds:-}; do
    [[ "$fd" =~ ^[0-9]+$ && "$fd" -gt 2 && "$fd" -lt 200 ]] || return 1
    eval "exec ${fd}>&-"
  done
  updater_lock_fds=""
}

updater_recover_bundle_tools() {
  local bundle
  for bundle in "$FUSION_INSTALL_PATH" "$installer_stage"; do
    if (
      assert_real_directory_chain "$bundle"
      [[ "$(/usr/bin/stat -f '%d:%i' "$bundle")" == "$installer_previous_identity" ]] &&
        installer_verify_existing "$bundle" &&
        installer_verify_requirement "$bundle" "$installer_previous_requirement"
    ); then
      updater_use_bundle_tools "$bundle"
      return 0
    fi
  done
  return 1
}

updater_rollback() {
  [[ -n "${installer_previous_identity:-}" ]] || return 0
  [[ "$(atomic_publication_identity "$installer_helper" "$installer_lock")" == "$installer_lock_identity" ]] || return 1
  local current displaced
  current="$(atomic_publication_identity "$installer_helper" "$FUSION_INSTALL_PATH")" || return 1
  displaced="$(atomic_publication_identity "$installer_helper" "$installer_stage")" || return 1
  # A failed swap can leave the original arrangement intact.
  [[ "$current" != "$installer_previous_identity" || "$displaced" != "$installer_published_identity" ]] || return 0
  [[ "$current" == "$installer_published_identity" && "$displaced" == "$installer_previous_identity" ]] || return 1
  installer_require_stopped
  swap_validated_directories_atomically "$installer_helper" "$installer_stage" "$FUSION_INSTALL_PATH" "$installer_published_identity" "$installer_previous_identity" || return 1
  updater_use_bundle_tools "$FUSION_INSTALL_PATH"
  [[ "$(atomic_publication_identity "$installer_helper" "$FUSION_INSTALL_PATH")" == "$installer_previous_identity" ]] || return 1
  installer_verify_existing "$FUSION_INSTALL_PATH" || return 1
  [[ "$(installer_designated_requirement "$FUSION_INSTALL_PATH")" == "$installer_previous_requirement" ]] || return 1
  installer_verify_requirement "$FUSION_INSTALL_PATH" "$installer_previous_requirement" || return 1
  printf 'Update rolled back to the previous signed application.\n'
}

updater_apply_cleanup() {
  local status="$1" restored=true
  trap - EXIT
  if [[ "$status" -ne 0 ]]; then
    if [[ "${updater_failure_reason:-unknown}" == replacement ]]; then
      if ! (installer_require_stopped); then
        updater_failure_reason=running
      else
        local permission_status=0
        updater_result_native --check-install-permission || permission_status=$?
        [[ "$permission_status" -ne 77 ]] || updater_failure_reason=permission
      fi
    fi
    updater_record_failure || printf 'Could not persist updater result.\n' >&2
  fi
  if [[ "${updater_recovery_allowed:-true}" != true ]]; then
    updater_release_profile_locks || true
    exit "$status"
  fi
  if [[ "$status" -ne 0 && -n "${installer_previous_identity:-}" ]] && ! updater_recover_bundle_tools; then
    updater_release_profile_locks || true
    printf 'Original signed bundle cannot be identified; retained paths and installer lock require inspection.\n' >&2
    exit "$status"
  fi
  if [[ "$status" -ne 0 ]] && ! (installer_require_stopped); then
    updater_release_profile_locks || true
    installer_release_lock || true
    printf 'Fusion is still running; staged update retained without replacement or relaunch.\n' >&2
    exit "$status"
  fi
  if [[ "$status" -ne 0 ]]; then
    if [[ "${updater_launch_succeeded:-false}" == true ]]; then restored=false; else updater_rollback || restored=false; fi
    printf 'Update failed; paired backup and displaced bundle retained.\n' >&2
  fi
  updater_release_profile_locks || restored=false
  installer_release_lock || restored=false
  if [[ "$status" -ne 0 && "$restored" == true ]] && (installer_require_stopped); then
    updater_relaunch || printf 'Could not relaunch Fusion; open it manually.\n' >&2
  fi
  if [[ "$status" -eq 0 ]]; then
    updater_native --clean-completed || printf 'Completed updater staging retained for a later launch.\n' >&2
  else
    updater_trash_work || printf 'Updater staging retained; move it to Trash manually.\n' >&2
  fi
  [[ "$restored" == true ]] || printf 'Exact rollback could not be proven; retained paths require manual inspection.\n' >&2
  exit "$status"
}

updater_relaunch() {
  (installer_verify_existing "$FUSION_INSTALL_PATH" && verify_fusion_developer_id_signature "$FUSION_INSTALL_PATH") || return 1
  /usr/bin/open "$FUSION_INSTALL_PATH"
}

updater_publish_locked() {
  local work="$1" version="$2" build="$3" backup="$4"
  local installer_expected_previous_identity="${6:-}"
  local updater_backup_identity
  updater_attempt="${7:-${updater_attempt:-}}"
  updater_failure_reason=replacement
  updater_recovery_allowed=false
  updater_work="$work"
  updater_lock_fds="$5"
  updater_launch_succeeded=false
  installer_previous_identity=""
  installer_published_identity=""
  installer_lock=""
  installer_lock_identity=""
  updater_use_bundle_tools "$FUSION_INSTALL_PATH"
  trap 'updater_apply_cleanup "$?"' EXIT
  if [[ -n "$installer_expected_previous_identity" &&
        "$(/usr/bin/stat -f '%d:%i' "$FUSION_INSTALL_PATH")" != "$installer_expected_previous_identity" ]]; then
    packaging_fail "installed application changed before updater handoff"
  fi
  updater_recovery_allowed=true
  updater_with_reason staged updater_target "$version" "$build"
  installer_verify_candidate() { updater_verify_candidate "$1"; }
  installer_register_and_verify() {
    installer_verify_candidate "$FUSION_INSTALL_PATH"
    installer_register
  }
  installer_after_swap() {
    # The tools stay with the old, trusted bundle across the swap.
    updater_use_bundle_tools "$installer_stage"
    updater_with_reason profile updater_verify_scoped_backup "$backup" || packaging_fail "post-swap private-root preservation check failed"
  }
  installer_before_lock_release() {
    # Publication and retention have verified the installed candidate. Persist
    # its exact identity before relaunch so the next launch can resume cleanup.
    # Cleanup failure must never roll back an otherwise successful update.
    updater_native --complete-work "$work" "$version" "$build" ||
      printf 'Could not record completed staging; retained for inspection.\n' >&2
    updater_failure_reason=profile
    updater_release_profile_locks || packaging_fail "could not release profile locks"
    updater_failure_reason=relaunch
    updater_relaunch || packaging_fail "could not relaunch updated Fusion"
    updater_launch_succeeded=true
    updater_failure_reason=replacement
  }
  updater_install_location
  updater_with_reason staged updater_compare_resources "$FUSION_INSTALL_PATH/Contents/Resources/Updater" "$work/Updater"
  updater_failure_reason=profile
  updater_backup_identity="$(/usr/bin/stat -f '%d:%i' "$backup")" || packaging_fail "current paired backup identity is unavailable"
  updater_failure_reason=replacement
  installer_publish "$work/Fusion.app" "$installer_helper" true "$backup" equal-only
}

updater_start_log() {
  local profile="$HOME/Library/Application Support/com.obsidian-raven.fusion.mac.dev" logs log
  updater_private_directory "$profile"
  logs="$profile/logs"
  if [[ ! -e "$logs" && ! -L "$logs" ]]; then /bin/mkdir -m 700 "$logs"; fi
  assert_real_directory_chain "$logs"
  [[ "$(/usr/bin/stat -f '%u' "$logs")" == "$(/usr/bin/id -u)" ]] || packaging_fail "profile logs have an unexpected owner"
  log="$(/usr/bin/mktemp "$logs/update.XXXXXX")" || packaging_fail "cannot create update log"
  updater_regular_file "$log"
  exec >>"$log" 2>&1
}

updater_main() {
  [[ ( $# -eq 6 && "$1" == --verify ) || ( $# -eq 6 && "$1" == --apply ) ]] || {
    printf 'Usage: update_candidate.sh --verify workDir version build dmgSize sha256 | --apply workDir version build FusionPID attemptUUID\n' >&2
    return 64
  }
  local app_root mode="$1" work="$2"
  if [[ "$mode" == --apply ]]; then
    [[ "$6" =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || return 64
    updater_attempt="$6"
    updater_failure_reason=unknown
  fi
  app_root="$(cd "$(/usr/bin/dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
  [[ "$app_root" == /Applications/Fusion.app/Contents/Resources/Updater ]] || {
    printf 'Automatic update must start from the installed updater.\n' >&2
    return 64
  }
  if [[ "$mode" == --apply ]]; then
    updater_result_helper="$app_root/update-helper"
    updater_failure_reason=replacement
    trap 'updater_handoff_failure "$?"' EXIT
  fi
  source "$app_root/script/packaging_common.sh"
  source "$app_root/script/install_candidate.sh"
  updater_bind_native_preservation
  # Do not freeze the build-time version: release metadata supplies the newer target.
  FUSION_INSTALL_PATH=/Applications/Fusion.app
  FUSION_APP_BUNDLE_NAME=Fusion.app
  FUSION_EXECUTABLE_NAME=FusionMac
  FUSION_BUNDLE_IDENTIFIER=com.obsidian-raven.fusion.mac.app
  export PATH=/usr/bin:/bin:/usr/sbin:/sbin
  unset PYTHONPATH PYTHONHOME BASH_ENV ENV
  updater_failure_reason=profile
  HOME="$(/usr/bin/dscl . -read "/Users/$(/usr/bin/id -un)" NFSHomeDirectory | /usr/bin/sed -n 's/^NFSHomeDirectory: //p')"
  assert_real_directory_chain "$HOME"
  export HOME
  updater_use_bundle_tools "$FUSION_INSTALL_PATH"
  updater_tools_ready=false
  if [[ "$mode" == --apply ]]; then
    updater_work="$work"
    installer_previous_identity=""
    installer_lock=""
    installer_lock_identity=""
    trap 'updater_apply_cleanup "$?"' EXIT
    updater_with_reason profile updater_start_log
  fi
  updater_with_reason permission updater_prerequisites
  updater_with_reason staged updater_private_directory "$work"
  updater_failure_reason=permission
  updater_regular_file "$app_root/atomic-publication"
  [[ -x "$app_root/atomic-publication" ]] || packaging_fail "precompiled updater helper is unavailable; install manually"
  updater_with_reason signature installer_verify_existing "$FUSION_INSTALL_PATH"
  updater_tools_ready=true
  if [[ "$mode" == --verify ]]; then
    updater_verify "$work" "$3" "$4" "$5" "$6"
  else
    updater_with_reason staged updater_compare_resources "$app_root" "$work/Updater"
    updater_with_reason staged updater_target "$3" "$4"
    updater_install_location
    updater_with_reason running updater_wait_for_exit "$5"
    updater_work="$work"
    installer_previous_identity=""
    installer_lock=""
    installer_lock_identity=""
    trap 'updater_apply_cleanup "$?"' EXIT
    updater_verify_candidate "$work/Fusion.app"
    updater_failure_reason=replacement
    # Failed exec must reach the EXIT trap instead of replacing the process.
    shopt -s execfail
    exec "$updater_tools_root/update-helper" --apply "$work" "$3" "$4" "$updater_attempt"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  umask 077
  updater_main "$@"
fi
