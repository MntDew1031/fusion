#!/bin/bash
set -euo pipefail

mode="${1:-run}"
# Isolated fixture dispatch must happen before any normal Fusion process lookup.
if [[ "$mode" == "--project-fixture" ]]; then
  shift
  exec /bin/bash "$(dirname "${BASH_SOURCE[0]}")/build_project_fixture.sh" "$@"
fi
case "$mode" in
  run|--build-only|--verify|--debug|--logs|--telemetry) ;;
  *) printf 'Usage: %s [--build-only|--verify|--debug|--logs|--telemetry|--project-fixture [fixture mode]]\n' "$0" >&2; exit 2 ;;
esac

app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
repository_root="$(cd "$app_root/../.." && pwd -P)"
packaging_common="$app_root/script/packaging_common.sh"
# shellcheck source=packaging_common.sh
source "$packaging_common"
freeze_packaging_contract
source "$app_root/script/signing_identity.sh"
codesign_identity="$(resolve_fusion_signing_identity "$app_root/Support/SigningIdentity.local")"

dist_root="$app_root/dist"
ensure_real_directory "$dist_root"
dist_root="$(cd "$dist_root" && pwd -P)"
if [[ "${FUSION_PACKAGING_BUILD_LOCK_HELD:-0}" != "1" ]]; then
  build_lock_source="$app_root/script/with_build_lock.swift"
  [[ -f "$build_lock_source" && ! -L "$build_lock_source" ]] || \
    packaging_fail "build lock helper source is missing or symbolic"
  build_lock_cache_parent="$app_root/.build"
  ensure_real_directory "$build_lock_cache_parent"
  build_lock_cache="$build_lock_cache_parent/packaging-lock-module-cache"
  ensure_real_directory "$build_lock_cache"
  exec /usr/bin/xcrun swift -module-cache-path "$build_lock_cache" \
    "$build_lock_source" "$dist_root/.fusion-build.lock" \
    /bin/bash "$app_root/script/build_and_run.sh" "$@"
fi

info_plist="$app_root/Support/Info.plist"
verify_packaging_plist "$info_plist"
app_bundle="$dist_root/$FUSION_APP_BUNDLE_NAME"
app_binary="$app_bundle/Contents/MacOS/$FUSION_EXECUTABLE_NAME"
legacy_app_binary="$dist_root/Fusion Mac.app/Contents/MacOS/FusionMac"
assert_exact_child_path "$dist_root" "$app_bundle" "$FUSION_APP_BUNDLE_NAME"
[[ ! -L "$app_bundle" ]] || packaging_fail "refusing symbolic staged app: $app_bundle"
if [[ -e "$app_bundle" ]]; then
  assert_real_directory_chain "$app_bundle"
fi

# The build loop replaces only this staged developer executable. Never match a
# generic process name that could also belong to a user's installed Fusion app.
while read -r app_pid; do
  if [[ -n "$app_pid" ]]; then
    app_command="$(/bin/ps -p "$app_pid" -o comm= 2>/dev/null || true)"
    if [[ "$app_command" == "$legacy_app_binary" ]]; then
      printf 'The legacy staged app is running at %s; close it manually before using the canonical staging path.\n' \
        "$legacy_app_binary" >&2
      exit 1
    fi
    if [[ "$app_command" == "$app_binary" ]]; then
      /bin/kill -TERM "$app_pid"
    fi
  fi
done < <(/usr/bin/pgrep -x "$FUSION_EXECUTABLE_NAME" 2>/dev/null || true)

runtime_source="$app_root/Runtime/dist/fusion-native-runtime.cjs"
icon_source="$app_root/Support/Fusion.icns"
npm --prefix "$repository_root" run build:native-runtime
[[ -f "$runtime_source" && ! -L "$runtime_source" ]] || \
  packaging_fail "native runtime build did not produce a regular helper file"

python3 "$app_root/TerminalSpike/renderer/prepare.py" --verify-existing
swift build --package-path "$app_root" --build-system native
app_build_dir="$(swift build --package-path "$app_root" --build-system native --show-bin-path)"
app_build_dir="$(cd "$app_build_dir" && pwd -P)"
app_executable="$app_build_dir/$FUSION_EXECUTABLE_NAME"
[[ -f "$app_executable" && ! -L "$app_executable" ]] || \
  packaging_fail "Swift build did not produce the expected regular executable"

temporary_root="$(/usr/bin/mktemp -d "$dist_root/.fusion-developer.XXXXXX")"
assert_fresh_same_parent_temp "$dist_root" "$temporary_root" ".fusion-developer."
atomic_publication_helper="$temporary_root/atomic-publication"
atomic_publication_module_cache="$temporary_root/swift-module-cache"
compile_atomic_publication_helper \
  "$atomic_publication_helper" "$atomic_publication_module_cache"
cleanup() {
  if [[ -d "$temporary_root" && ! -L "$temporary_root" && \
        "$(/usr/bin/dirname "$temporary_root")" == "$dist_root" && \
        "$(/usr/bin/basename "$temporary_root")" == ".fusion-developer."* ]]; then
    /bin/rm -rf "$temporary_root"
  fi
}
trap cleanup EXIT

staged_bundle="$temporary_root/$FUSION_APP_BUNDLE_NAME"
assemble_bundle_payload "$staged_bundle" "$app_executable" "$runtime_source" "$info_plist" \
  "$app_build_dir/FusionTerminalBootstrap" "$app_build_dir/SwiftTerm_SwiftTerm.bundle" \
  "$app_root/TerminalSpike/renderer/.build-deps/SwiftTerm/Sources/SwiftTerm/Apple/Metal/Shaders.metal" \
  "$app_root/TerminalSpike/renderer/Policy/LICENSE" "$app_build_dir/FusionLanguageServiceHelper" \
  "$icon_source"
"$app_root/script/package_remote_helper.sh" --stage "$staged_bundle"
"$app_root/script/verify_spotlight_candidate.sh" --bundle "$staged_bundle"
sign_bundle_payload "$staged_bundle" "$codesign_identity"
"$app_root/script/verify_spotlight_candidate.sh" --signed-bundle "$staged_bundle"

if [[ -e "$app_bundle" || -L "$app_bundle" ]]; then
  [[ ! -L "$app_bundle" ]] || packaging_fail "staged app became symbolic before publication"
  if ! destination_identity="$(atomic_publication_identity \
    "$atomic_publication_helper" "$app_bundle")"; then
    packaging_fail "could not capture the validated staged app identity"
  fi
  assert_real_directory_chain "$app_bundle"
  if ! swap_validated_directories_atomically \
    "$atomic_publication_helper" "$staged_bundle" "$app_bundle" \
    "$destination_identity"; then
    packaging_fail "the existing staged app changed during atomic publication"
  fi
else
  if ! publish_new_directory_exclusively \
    "$atomic_publication_helper" "$staged_bundle" "$app_bundle"; then
    packaging_fail "another path claimed the staged app destination during publication"
  fi
fi
[[ -d "$app_bundle" && ! -L "$app_bundle" ]] || \
  packaging_fail "published app is missing or symbolic"
[[ -d "$temporary_root" && ! -L "$temporary_root" && \
   "$(/usr/bin/dirname "$temporary_root")" == "$dist_root" && \
   "$(/usr/bin/basename "$temporary_root")" == ".fusion-developer."* ]] || \
  packaging_fail "refusing to remove an unverified developer staging root"
/bin/rm -rf "$temporary_root"
trap - EXIT

if [[ "$mode" == "--build-only" ]]; then
  printf 'Developer app built: %s\n' "$app_bundle"
  exit 0
fi

if [[ "$mode" == "--debug" ]]; then
  exec /usr/bin/lldb -- "$app_binary"
fi

/usr/bin/open -n "$app_bundle"
case "$mode" in
  --verify)
    for attempt in 1 2 3 4 5; do
      while read -r app_pid; do
        if [[ -n "$app_pid" ]] && [[ "$(/bin/ps -p "$app_pid" -o comm= 2>/dev/null || true)" == "$app_binary" ]]; then
          printf 'Launched developer app (PID %s): %s\n' "$app_pid" "$app_bundle"
          exit 0
        fi
      done < <(/usr/bin/pgrep -x "$FUSION_EXECUTABLE_NAME" 2>/dev/null || true)
      /bin/sleep 1
    done
    printf 'The app was built but its launch was not confirmed. Inspect Console for FusionMac.\n' >&2
    exit 1
    ;;
  --logs)
    exec /usr/bin/log stream --info --style compact --predicate 'process == "FusionMac"'
    ;;
  --telemetry)
    exec /usr/bin/log stream --info --style compact --predicate 'subsystem == "com.obsidian-raven.fusion.mac.app"'
    ;;
esac
