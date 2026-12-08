#!/bin/bash
set -euo pipefail

app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
packaging_common="$app_root/script/packaging_common.sh"
# shellcheck source=packaging_common.sh
source "$packaging_common"
freeze_packaging_contract

fail() {
  packaging_fail "Spotlight candidate: $1"
}

verify_bundle() {
  local bundle="$1"
  local plist="$bundle/Contents/Info.plist"
  local executable="$bundle/Contents/MacOS/$FUSION_EXECUTABLE_NAME"
  local runtime="$bundle/Contents/Resources/fusion-native-runtime.cjs"
  local icon="$bundle/Contents/Resources/Fusion.icns"
  local version build

  [[ "$bundle" == /* ]] || fail "bundle path must be absolute"
  [[ -d "$bundle" && ! -L "$bundle" ]] || fail "bundle is not a real directory: $bundle"
  assert_real_directory_chain "$bundle"
  [[ "$(/usr/bin/basename "$bundle")" == "$FUSION_APP_BUNDLE_NAME" ]] || \
    fail "bundle filename must be exactly $FUSION_APP_BUNDLE_NAME"
  [[ -d "$bundle/Contents" && ! -L "$bundle/Contents" ]] || \
    fail "Contents is missing or symbolic"
  assert_real_directory_chain "$bundle/Contents"
  [[ -d "$bundle/Contents/MacOS" && ! -L "$bundle/Contents/MacOS" ]] || \
    fail "Contents/MacOS is missing or symbolic"
  assert_real_directory_chain "$bundle/Contents/MacOS"
  [[ -d "$bundle/Contents/Resources" && ! -L "$bundle/Contents/Resources" ]] || \
    fail "Contents/Resources is missing or symbolic"
  assert_real_directory_chain "$bundle/Contents/Resources"
  [[ -f "$plist" && ! -L "$plist" ]] || fail "Info.plist is missing or symbolic"
  [[ -f "$executable" && ! -L "$executable" && -x "$executable" ]] || \
    fail "the declared executable is missing, symbolic, or not executable"
  [[ -f "$runtime" && ! -L "$runtime" && -s "$runtime" ]] || \
    fail "the bundled native runtime is missing, symbolic, or empty"
  [[ ! -e "$bundle/Contents/Resources/QAProfile.plist" && ! -L "$bundle/Contents/Resources/QAProfile.plist" ]] || \
    fail "private QA metadata must not ship in a normal candidate"
  [[ ! -e "$bundle/Contents/Resources/CustomCatalog.sb" && ! -L "$bundle/Contents/Resources/CustomCatalog.sb" ]] || \
    fail "Custom catalog QA sandbox must not ship in a normal candidate"
  local qa_marker_status marker
  for marker in 'Fusion ChatGPT Catalog QA' \
                'Custom catalog QA permits only its pinned 127.0.0.1 fixture.' \
                'fusion-render328-fixture' \
                'browser-agent-webcontent-'; do
    qa_marker_status=0
    LC_ALL=C /usr/bin/grep -aFq "$marker" "$executable" || qa_marker_status=$?
    [[ "$qa_marker_status" -eq 1 ]] || {
      [[ "$qa_marker_status" -ne 0 ]] || fail "QA composition or diagnostic must not ship in a normal candidate: $marker"
      fail "could not inspect the executable for QA composition"
    }
  done
  verify_app_icon_file "$icon"
  verify_app_icon_assets "$bundle/Contents/Resources"

  verify_terminal_bundle_payload "$bundle"
  verify_language_service_bundle_payload "$bundle"
  verify_packaging_plist "$plist"
  version="$(packaging_plist_value "$plist" CFBundleShortVersionString)"
  build="$(packaging_plist_value "$plist" CFBundleVersion)"

  printf 'Bundle identity: %s (%s build %s)\n' "$FUSION_BUNDLE_IDENTIFIER" "$version" "$build"
  printf 'Bundle display: Fusion\n'
}

verify_signed_bundle() {
  local bundle="$1"
  verify_bundle "$bundle"
  /usr/bin/codesign --verify --deep --strict "$bundle" || \
    fail "bundle signature verification failed"
  verify_native_helper_signing_identities "$bundle"
  printf 'Bundle signature: strict verification passed\n'
}

wait_for_spotlight_metadata() {
  local key="$1"
  local expected="$2"
  local actual=""
  local attempt

  for attempt in {1..20}; do
    actual="$(/usr/bin/mdls -raw -name "$key" "$FUSION_INSTALL_PATH" 2>/dev/null || true)"
    if [[ "$actual" == "$expected" ]]; then
      printf 'Spotlight metadata %s: %s\n' "$key" "$actual"
      return 0
    fi
    /bin/sleep 1
  done
  fail "mdls $key did not become $expected (last value: $actual)"
}

wait_for_spotlight_discovery() {
  local attempt
  local results=""

  for attempt in {1..20}; do
    results="$(/usr/bin/mdfind -onlyin /Applications \
      "kMDItemCFBundleIdentifier == '$FUSION_BUNDLE_IDENTIFIER'c" 2>/dev/null || true)"
    if exact_path_in_lines "$FUSION_INSTALL_PATH" "$results"; then
      printf 'Spotlight discovery: %s\n' "$FUSION_INSTALL_PATH"
      return 0
    fi
    /bin/sleep 1
  done
  fail "mdfind did not return the canonical installed bundle"
}

find_exact_process() {
  local expected_executable="$FUSION_INSTALL_PATH/Contents/MacOS/$FUSION_EXECUTABLE_NAME"
  local pid command

  while IFS= read -r pid; do
    [[ -n "$pid" ]] || continue
    command="$(/bin/ps -p "$pid" -o comm= 2>/dev/null || true)"
    if exact_value_matches "$command" "$expected_executable"; then
      printf '%s\n' "$pid"
      return 0
    fi
  done < <(/usr/bin/pgrep -x "$FUSION_EXECUTABLE_NAME" 2>/dev/null || true)
  return 1
}

wait_for_exact_process() {
  local maximum_attempts="$1"
  local pid=""
  local attempt

  for ((attempt = 1; attempt <= maximum_attempts; attempt += 1)); do
    if pid="$(find_exact_process)"; then
      printf '%s\n' "$pid"
      return 0
    fi
    /bin/sleep 0.25
  done
  return 1
}

verify_installed_launch() {
  local launch_mode="$1"
  local pid=""

  [[ ! -L "$FUSION_INSTALL_PATH" ]] || \
    fail "the canonical installed bundle must not be symbolic"
  verify_signed_bundle "$FUSION_INSTALL_PATH"
  wait_for_spotlight_metadata kMDItemCFBundleIdentifier "$FUSION_BUNDLE_IDENTIFIER"
  wait_for_spotlight_metadata kMDItemDisplayName Fusion
  wait_for_spotlight_metadata kMDItemContentType com.apple.application-bundle
  wait_for_spotlight_discovery

  if pid="$(find_exact_process)"; then
    fail "Fusion is already running from the canonical path as PID $pid; terminate it before launch acceptance"
  fi

  case "$launch_mode" in
    open-b)
      /usr/bin/open -b "$FUSION_BUNDLE_IDENTIFIER"
      pid="$(wait_for_exact_process 80)" || \
        fail "open -b did not launch the canonical installed executable"
      ;;
    spotlight)
      printf 'Spotlight manual step: press Cmd-Space, type Fusion, and press Return.\n'
      pid="$(wait_for_exact_process 240)" || \
        fail "Spotlight did not launch the canonical installed executable within 60 seconds"
      ;;
    *)
      fail "unknown launch verification mode"
      ;;
  esac

  /usr/bin/xcrun swift "$app_root/script/verify_foreground_window.swift" \
    "$pid" "$FUSION_BUNDLE_IDENTIFIER" \
    "$FUSION_INSTALL_PATH/Contents/MacOS/$FUSION_EXECUTABLE_NAME"
  printf 'Spotlight path: %s\n' "$FUSION_INSTALL_PATH"
  printf 'Launch mechanism: %s\n' "$launch_mode"
  printf 'LaunchServices PID: %s\n' "$pid"
}

case "${1:-}" in
  --bundle)
    [[ $# -eq 2 ]] || fail "usage: $0 --bundle /path/to/Fusion.app"
    verify_bundle "$2"
    verify_packaged_update_feed_plist "$2/Contents/Info.plist"
    ;;
  --signed-bundle)
    [[ $# -eq 2 ]] || fail "usage: $0 --signed-bundle /path/to/Fusion.app"
    verify_signed_bundle "$2"
    verify_packaged_update_feed_plist "$2/Contents/Info.plist"
    ;;
  --installed)
    [[ $# -eq 1 ]] || fail "usage: $0 --installed"
    verify_installed_launch open-b
    ;;
  --spotlight)
    [[ $# -eq 1 ]] || fail "usage: $0 --spotlight"
    verify_installed_launch spotlight
    ;;
  *)
    fail "usage: $0 --bundle /path/to/Fusion.app | --signed-bundle /path/to/Fusion.app | --installed | --spotlight"
    ;;
esac
