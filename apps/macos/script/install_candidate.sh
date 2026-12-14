#!/bin/bash
# Functions remain sourceable for disposable integration tests. CLI destinations
# and packaging expectations are never configurable through environment flags.

installer_usage() {
  cat <<'HELP'
Usage: install_candidate.sh --candidate /absolute/path/Fusion.app [--defer-launch] [--paired-backup /absolute/path]
       install_candidate.sh --help

Install the signed version in Support/Packaging.conf at /Applications/Fusion.app.
Quit the canonical Fusion app first. The installer never terminates a process.
It validates and stages the candidate, publishes atomically, registers Spotlight,
and launches the installed app through the existing installed acceptance check.
With --defer-launch, it verifies the signed installed bundle without launching it.
Normal launch and installed acceptance remain pending for a separate later step.
Pass this install's verified backup with --paired-backup when the chat store
has retired its legacy directory.
After success, retain the newest displaced bundle, newest full backup, newest
three scoped backups, and all backups still required by preservation proofs.
Only installer-owned paths are pruned; removed paths are printed.
HELP
}

installer_verify_candidate() {
  "$packaging_app_root/script/package_remote_helper.sh" --verify "$1" || packaging_fail "remote helper payload verification failed"
  /bin/bash "$packaging_app_root/script/verify_spotlight_candidate.sh" --signed-bundle "$1" || packaging_fail "candidate signature or packaging validation failed"
}

installer_signature_identity() {
  local details cdhash
  details="$(/usr/bin/codesign -d --verbose=4 "$1" 2>&1)" || return 1
  cdhash="$(printf '%s\n' "$details" | /usr/bin/awk '/^CDHash=/{sub(/^CDHash=/, ""); print}')"
  [[ "$cdhash" =~ ^[[:xdigit:]]{40,64}$ ]] || packaging_fail "candidate has no exact code directory hash"
  printf '%s\n' "$cdhash"
}

installer_designated_requirement() {
  local details requirement
  details="$(/usr/bin/codesign -d -r- "$1" 2>&1)" || return 1
  requirement="$(printf '%s\n' "$details" | /usr/bin/sed -n 's/^designated => //p')"
  [[ -n "$requirement" && "$requirement" != *$'\n'* ]] || return 1
  printf '%s\n' "$requirement"
}

installer_verify_requirement() {
  /usr/bin/codesign --verify --deep --strict -R "=$2" "$1"
}

# Pin the exact legacy requirement text without embedding its subject name.
installer_legacy_distribution_requirement_sha256() {
  printf '%s\n' '9838d6d7175add61b848f76a3f724ecda238dcb6ab63f90318941efa97f34e50'
}

installer_verify_signing_continuity() {
  local installed="$1" candidate="$2" installed_requirement="$3" candidate_requirement="$4" policy="${5:-allow-migration}" decision
  [[ "$policy" == allow-migration || "$policy" == equal-only ]] || packaging_fail "invalid signing continuity policy"
  local new_requirement='identifier "com.obsidian-raven.fusion.mac.app" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = "TEAMIDTODO"'
  if [[ "$candidate_requirement" == "$installed_requirement" ]]; then
    decision='exact designated requirement equality'
  elif [[ "$policy" == allow-migration && "$candidate_requirement" == "$new_requirement" ]]; then
    local observed_digest
    observed_digest="$(printf '%s' "$installed_requirement" | /usr/bin/shasum -a 256)" || packaging_fail "cannot hash the installed requirement"
    [[ "${observed_digest%% *}" == "$(installer_legacy_distribution_requirement_sha256)" ]] ||
      packaging_fail "candidate designated requirement differs from the installed release"
    decision='verified one-way Apple Distribution to Developer ID migration'
  else
    packaging_fail "candidate designated requirement differs from the installed release"
  fi
  # An arbitrary signature can embed the same requirement text.
  installer_verify_requirement "$installed" "$installed_requirement" ||
    packaging_fail "installed signature does not satisfy its designated requirement"
  installer_verify_requirement "$candidate" "$candidate_requirement" ||
    packaging_fail "candidate signature does not satisfy its designated requirement"
  printf 'Signing continuity: %s\n' "$decision"
}

installer_payload_digest() {
  /usr/bin/shasum -a 256 "$1"
}

installer_fingerprint() {
  local bundle="$1" leaf digest
  installer_signature_identity "$bundle" || packaging_fail "cannot fingerprint candidate signature"
  for leaf in Contents/Info.plist "Contents/MacOS/$FUSION_EXECUTABLE_NAME" Contents/Resources/fusion-native-runtime.cjs Contents/Resources/Fusion.icns; do
    [[ -f "$bundle/$leaf" && ! -L "$bundle/$leaf" ]] || packaging_fail "missing or symbolic payload: $bundle/$leaf"
    digest="$(installer_payload_digest "$bundle/$leaf")" || packaging_fail "cannot hash candidate payload: $leaf"
    [[ "${digest%% *}" =~ ^[[:xdigit:]]{64}$ ]] || packaging_fail "candidate payload digest is malformed: $leaf"
    printf '%s %s\n' "${digest%% *}" "$leaf"
  done
}

installer_verify_existing() {
  local bundle="$1"
  assert_real_directory_chain "$bundle"
  [[ -f "$bundle/Contents/Info.plist" && ! -L "$bundle/Contents/Info.plist" ]] || packaging_fail "canonical path contains an unexpected bundle"
  [[ "$(packaging_plist_value "$bundle/Contents/Info.plist" CFBundleIdentifier)" == "$FUSION_BUNDLE_IDENTIFIER" ]] || packaging_fail "canonical path belongs to a different app"
  /usr/bin/codesign --verify --deep --strict "$bundle" || packaging_fail "existing canonical signature is invalid"
}

installer_require_stopped() {
  local executable="$FUSION_INSTALL_PATH/Contents/MacOS/$FUSION_EXECUTABLE_NAME" processes command
  # Fail closed if process inspection is unavailable; never turn a denied ps
  # call into an assertion that the app is stopped.
  processes="$(/bin/ps -axo comm=)" || packaging_fail "cannot inspect running applications"
  while IFS= read -r command; do
    [[ "$command" != "$executable" ]] || packaging_fail "canonical Fusion is running; quit it before installing"
  done <<<"$processes"
}

installer_private_root_guard() {
  if [[ -n "${1:-}" ]]; then set -- --paired-backup "$1"; else set --; fi
  /usr/bin/python3 "$packaging_app_root/script/private_root_cardinality.py" \
    --home "$HOME" --backups "$HOME/Fusion-Recovery-Backups.noindex" \
    --build "$FUSION_EXPECTED_BUILD" --retire-legacy "$@" || packaging_fail "private-root preservation check failed"
}

installer_prune_retained() {
  local displaced="${1:-}" paired="${2:-}"
  set -- --applications "$(/usr/bin/dirname "$FUSION_INSTALL_PATH")" \
    --backups "$HOME/Fusion-Recovery-Backups.noindex" --build "$FUSION_EXPECTED_BUILD"
  [[ -z "$displaced" ]] || set -- "$@" --displaced "$(/usr/bin/dirname "$(/usr/bin/dirname "$displaced")")"
  [[ -z "$paired" ]] || set -- "$@" --paired-backup "$paired"
  /usr/bin/python3 "$packaging_app_root/script/installer_retention.py" "$@" || packaging_fail "installed app verified but retention did not complete"
}

installer_register() {
  local registrar="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  "$registrar" -f "$FUSION_INSTALL_PATH" || packaging_fail "LaunchServices registration failed"
  /usr/bin/mdimport "$FUSION_INSTALL_PATH" || packaging_fail "Spotlight import failed"
}

installer_verify_installed_launch() {
  /bin/bash "$packaging_app_root/script/verify_spotlight_candidate.sh" --installed || packaging_fail "installed launch or Spotlight verification failed"
}

installer_register_and_verify() {
  installer_register
  if [[ "${1:-false}" == true ]]; then
    installer_verify_candidate "$FUSION_INSTALL_PATH"
  else
    installer_verify_installed_launch
  fi
}

installer_release_lock() {
  if [[ -n "${installer_lock_identity:-}" && -d "${installer_lock:-}" && ! -L "$installer_lock" ]]; then
    if [[ "$(atomic_publication_identity "$installer_helper" "$installer_lock")" == "$installer_lock_identity" ]]; then
      /bin/rmdir "$installer_lock" || return 1
    fi
  fi
  installer_lock_identity=""
}

installer_cleanup() {
  local status="$1"
  installer_report "$status"
  installer_release_lock || true
  if [[ "${installer_helper_work:-}" == /private/tmp/fusion-install-helper.* && -d "$installer_helper_work" && ! -L "$installer_helper_work" ]]; then
    /bin/rm -rf "$installer_helper_work"
  fi
}

installer_report() {
  local status="$1"
  if [[ "$status" -ne 0 ]]; then
    printf 'Fusion installation or retention did not complete; retained paths require inspection.\n' >&2
    printf 'Canonical path: %s\n' "$FUSION_INSTALL_PATH" >&2
    [[ -z "${installer_stage:-}" ]] || printf 'Retained staging / displaced bundle: %s\n' "$installer_stage" >&2
  fi
}

installer_publish() {
  local candidate="$1" helper="$2" defer_launch="${3:-false}" paired_backup="${4:-}" signing_policy="${5:-allow-migration}"
  [[ "$signing_policy" == allow-migration || "$signing_policy" == equal-only ]] || packaging_fail "invalid signing continuity policy"
  [[ "$defer_launch" == true || "$defer_launch" == false ]] || packaging_fail "invalid launch deferral choice"
  local parent expected_identity="" expected_fingerprint candidate_identity staged_identity candidate_requirement installed_requirement
  parent="$(/usr/bin/dirname "$FUSION_INSTALL_PATH")"
  assert_real_directory_chain "$parent"
  installer_helper="$helper"
  installer_lock="$parent/.fusion-install.lock"
  [[ ! -e "$installer_lock" && ! -L "$installer_lock" ]] || packaging_fail "another installation or retained lock exists: $installer_lock"
  /bin/mkdir -m 700 "$installer_lock" || packaging_fail "could not claim exclusive installer lock"
  if [[ -n "${installer_expected_previous_identity:-}" &&
        "$(/usr/bin/stat -f '%d:%i' "$FUSION_INSTALL_PATH")" != "$installer_expected_previous_identity" ]]; then
    /bin/rmdir "$installer_lock" || packaging_fail "could not release installer lock"
    packaging_fail "installed application changed before publication"
  fi
  installer_lock_identity="$(atomic_publication_identity "$helper" "$installer_lock")"
  assert_real_directory_chain "$candidate"
  [[ "$candidate" != "$FUSION_INSTALL_PATH" && "$candidate" != "$FUSION_INSTALL_PATH/"* ]] || packaging_fail "candidate cannot be the installed bundle or one of its descendants"
  [[ "$(/usr/bin/basename "$candidate")" == "$FUSION_APP_BUNDLE_NAME" ]] || packaging_fail "candidate must be named Fusion.app"
  [[ ! -L "$FUSION_INSTALL_PATH" ]] || packaging_fail "canonical install path is symbolic"
  installer_require_stopped
  installer_verify_candidate "$candidate"
  candidate_identity="$(atomic_publication_identity "$helper" "$candidate")"
  expected_fingerprint="$(installer_fingerprint "$candidate")" || packaging_fail "candidate fingerprint is unavailable"
  if [[ -e "$FUSION_INSTALL_PATH" ]]; then
    installer_verify_existing "$FUSION_INSTALL_PATH"
    candidate_requirement="$(installer_designated_requirement "$candidate")" || packaging_fail "candidate designated requirement is unavailable"
    installed_requirement="$(installer_designated_requirement "$FUSION_INSTALL_PATH")" || packaging_fail "installed designated requirement is unavailable"
    installer_verify_signing_continuity "$FUSION_INSTALL_PATH" "$candidate" "$installed_requirement" "$candidate_requirement" "$signing_policy"
    expected_identity="$(atomic_publication_identity "$helper" "$FUSION_INSTALL_PATH")"
    [[ "$candidate_identity" != "$expected_identity" ]] || packaging_fail "candidate and installed bundle are the same directory"
  fi

  installer_stage="$(/usr/bin/mktemp -d "$parent/.fusion-install.XXXXXX")"
  assert_fresh_same_parent_temp "$parent" "$installer_stage" .fusion-install.
  /bin/chmod 700 "$installer_stage"
  make_new_directory "$installer_stage/payload.noindex"
  installer_stage="$installer_stage/payload.noindex/$FUSION_APP_BUNDLE_NAME"
  assert_new_path "$installer_stage"
  /usr/bin/ditto "$candidate" "$installer_stage" || packaging_fail "candidate copy failed"
  installer_verify_candidate "$installer_stage"
  [[ "$(installer_fingerprint "$installer_stage")" == "$expected_fingerprint" ]] || packaging_fail "staged candidate differs from validated source"
  [[ "$(atomic_publication_identity "$helper" "$candidate")" == "$candidate_identity" ]] || packaging_fail "candidate directory changed during staging"
  [[ "$(installer_fingerprint "$candidate")" == "$expected_fingerprint" ]] || packaging_fail "candidate payload changed during staging"
  staged_identity="$(atomic_publication_identity "$helper" "$installer_stage")"
  installer_require_stopped
  if [[ -n "$expected_identity" ]]; then
    [[ "$(installer_designated_requirement "$installer_stage")" == "$candidate_requirement" &&
       "$(installer_designated_requirement "$FUSION_INSTALL_PATH")" == "$installed_requirement" ]] ||
      packaging_fail "designated requirement changed before replacement"
    installer_private_root_guard "$paired_backup"
    installer_verify_candidate "$installer_stage"
    [[ "$(installer_fingerprint "$installer_stage")" == "$expected_fingerprint" ]] ||
      packaging_fail "staged candidate changed before replacement"
    # Record both identities before publication so the updater can roll back
    # post-publication failures while this same installer lock is still held.
    installer_previous_requirement="$installed_requirement"
    installer_previous_identity="$expected_identity"
    installer_published_identity="$staged_identity"
    swap_validated_directories_atomically "$helper" "$installer_stage" "$FUSION_INSTALL_PATH" "$expected_identity" "$staged_identity" || packaging_fail "atomic replacement failed; retained bundles require inspection"
    if declare -F installer_after_swap >/dev/null; then
      installer_after_swap
    fi
  else
    publish_new_directory_exclusively "$helper" "$installer_stage" "$FUSION_INSTALL_PATH" || packaging_fail "exclusive installation failed; destination was retained"
  fi
  [[ "$(atomic_publication_identity "$installer_helper" "$FUSION_INSTALL_PATH")" == "$staged_identity" ]] || packaging_fail "installed directory changed after publication"
  installer_verify_candidate "$FUSION_INSTALL_PATH"
  [[ "$(installer_fingerprint "$FUSION_INSTALL_PATH")" == "$expected_fingerprint" ]] || packaging_fail "installed candidate differs from validated source"
  installer_register_and_verify "$defer_launch"
  if [[ -n "$expected_identity" ]]; then
    installer_prune_retained "$installer_stage" "$paired_backup"
  else
    installer_prune_retained "" "$paired_backup"
  fi
  if declare -F installer_before_lock_release >/dev/null; then
    installer_before_lock_release
  fi
  installer_release_lock || packaging_fail "could not release installer lock"
  if [[ "$defer_launch" == true ]]; then
    printf 'Installed signed bundle verified; launch and installed acceptance deferred: %s (%s build %s)\n' "$FUSION_INSTALL_PATH" "$FUSION_EXPECTED_VERSION" "$FUSION_EXPECTED_BUILD"
  else
    printf 'Installed and verified: %s (%s build %s)\n' "$FUSION_INSTALL_PATH" "$FUSION_EXPECTED_VERSION" "$FUSION_EXPECTED_BUILD"
  fi
  if [[ -n "$expected_identity" ]]; then
    printf 'Displaced bundle retained: %s\n' "$installer_stage"
  fi
}

installer_main() {
  if [[ $# -eq 1 && "$1" == --help ]]; then installer_usage; return; fi
  [[ $# -ge 2 && "$1" == --candidate ]] || { installer_usage >&2; return 64; }
  local candidate="$2" app_root helper defer_launch=false paired_backup=""
  shift 2
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --defer-launch)
        [[ "$defer_launch" == false ]] || { installer_usage >&2; return 64; }
        defer_launch=true
        shift
        ;;
      --paired-backup)
        [[ $# -ge 2 && -z "$paired_backup" && "$2" == /* && "$2" != *$'\n'* && "$2" != *$'\r'* ]] ||
          { installer_usage >&2; return 64; }
        paired_backup="$2"
        shift 2
        ;;
      *) installer_usage >&2; return 64 ;;
    esac
  done
  app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
  # shellcheck source=packaging_common.sh
  source "$app_root/script/packaging_common.sh"
  freeze_packaging_contract
  [[ "$candidate" == /* && "$candidate" != *$'\n'* && "$candidate" != *$'\r'* ]] || packaging_fail "candidate must be an absolute single-line path"
  installer_helper_work="$(/usr/bin/mktemp -d /private/tmp/fusion-install-helper.XXXXXX)"
  helper="$installer_helper_work/atomic-publication"
  installer_helper="$helper"
  installer_stage=""
  installer_lock=""
  installer_lock_identity=""
  trap 'installer_cleanup "$?"' EXIT
  compile_atomic_publication_helper "$helper" "$installer_helper_work/module-cache"
  installer_publish "$candidate" "$helper" "$defer_launch" "$paired_backup"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  installer_main "$@"
fi
