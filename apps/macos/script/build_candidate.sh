#!/bin/bash
set -euo pipefail

app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
repository_root="$(cd "$app_root/../.." && pwd -P)"
packaging_common="$app_root/script/packaging_common.sh"
# shellcheck source=packaging_common.sh
source "$packaging_common"
freeze_packaging_contract
track=stable
if [[ $# -ne 0 ]]; then
  [[ $# -eq 2 && "$1" == --track && ( "$2" == stable || "$2" == beta ) ]] || {
    printf 'Usage: %s [--track stable|beta]\n' "${0##*/}" >&2
    exit 64
  }
  track="$2"
fi
readonly track
export FUSION_RELEASE_PROFILE
export SDKROOT="$(/usr/bin/xcrun --no-cache --sdk macosx --show-sdk-path)"

info_plist="$app_root/Support/Info.plist"
verify_packaging_plist "$info_plist"
version="$FUSION_EXPECTED_VERSION"
build="$FUSION_EXPECTED_BUILD"
source "$app_root/script/signing_identity.sh"
codesign_identity="$(resolve_fusion_signing_identity "$app_root/Support/SigningIdentity.local")"

dist_root="$app_root/dist"
candidate_parent="$dist_root/candidates.noindex"
ensure_real_directory "$dist_root"
ensure_real_directory "$candidate_parent"
dist_root="$(cd "$dist_root" && pwd -P)"
candidate_parent="$(cd "$candidate_parent" && pwd -P)"

candidate_suffix=""
[[ "$FUSION_RELEASE_PROFILE" == public ]] && candidate_suffix="-public"
[[ "${track:-stable}" == beta ]] && candidate_suffix="$candidate_suffix-beta"
candidate_leaf="$version-$build$candidate_suffix"
archive_leaf="Fusion-$version-$build$candidate_suffix.zip"
candidate_root="$candidate_parent/$candidate_leaf"
app_bundle="$candidate_root/$FUSION_APP_BUNDLE_NAME"
archive="$candidate_parent/$archive_leaf"
assert_exact_child_path "$candidate_parent" "$candidate_root" "$candidate_leaf"
assert_exact_child_path "$candidate_parent" "$archive" "$archive_leaf"
assert_new_path "$candidate_root"
assert_new_path "$archive"

runtime_source="$app_root/Runtime/dist/fusion-native-runtime.cjs"
icon_source="$app_root/Support/Fusion.icns"
npm --prefix "$repository_root" run build:native-runtime
[[ -f "$runtime_source" && ! -L "$runtime_source" ]] || \
  packaging_fail "native runtime build did not produce a regular helper file"

python3 "$app_root/TerminalSpike/renderer/prepare.py" --verify-existing
swift_scratch="${FUSION_SWIFTPM_SCRATCH:-$app_root/.build}"
swift_build=(swift build --package-path "$app_root" --scratch-path "$swift_scratch" --build-system native
  -Xswiftc -DFUSION_RELEASE_BUILD -Xswiftc -gnone
  -Xswiftc -file-prefix-map -Xswiftc "$repository_root=."
  -Xlinker -S)
if [[ "$track" == beta ]]; then
  swift_build+=(-Xswiftc -DFUSION_LINKED_MACS_BETA)
fi
"${swift_build[@]}"
app_build_dir="$("${swift_build[@]}" --show-bin-path)"
app_build_dir="$(cd "$app_build_dir" && pwd -P)"
app_executable="$app_build_dir/$FUSION_EXECUTABLE_NAME"
[[ -f "$app_executable" && ! -L "$app_executable" ]] || \
  packaging_fail "Swift build did not produce the expected regular executable"

temporary_root="$(/usr/bin/mktemp -d "$candidate_parent/.fusion-candidate-$version-$build.XXXXXX")"
assert_fresh_same_parent_temp "$candidate_parent" "$temporary_root" ".fusion-candidate-$version-$build."
candidate_root_owned=0
archive_owned=0
cleanup() {
  if [[ "$candidate_root_owned" -eq 1 && -d "$candidate_root" && ! -L "$candidate_root" ]]; then
    /usr/bin/trash "$candidate_root"
  fi
  if [[ "$archive_owned" -eq 1 && -f "$archive" && ! -L "$archive" ]]; then
    /usr/bin/trash "$archive"
  fi
  if [[ -d "$temporary_root" && ! -L "$temporary_root" && \
        "$(/usr/bin/dirname "$temporary_root")" == "$candidate_parent" && \
        "$(/usr/bin/basename "$temporary_root")" == ".fusion-candidate-$version-$build."* ]]; then
    /usr/bin/trash "$temporary_root"
  fi
}
trap cleanup EXIT

staged_bundle="$temporary_root/$FUSION_APP_BUNDLE_NAME"
staged_archive="$temporary_root/$archive_leaf"
assemble_bundle_payload "$staged_bundle" "$app_executable" "$runtime_source" "$info_plist" \
  "$app_build_dir/FusionTerminalBootstrap" "$app_build_dir/SwiftTerm_SwiftTerm.bundle" \
  "$app_root/TerminalSpike/renderer/.build-deps/SwiftTerm/Sources/SwiftTerm/Apple/Metal/Shaders.metal" \
  "$app_root/TerminalSpike/renderer/Policy/LICENSE" "$app_build_dir/FusionLanguageServiceHelper" \
  "$icon_source"
stamp_build_track_plist "$staged_bundle/Contents/Info.plist" "$track"
/usr/bin/python3 -B "$app_root/script/verify_release_build.py" --track "$track" \
  --bundle "$staged_bundle" --stamp-localization
FUSION_SWIFTPM_SCRATCH="$swift_scratch" /usr/bin/python3 -B "$app_root/script/normalize_swift_diagnostics.py" \
  "$staged_bundle/Contents/MacOS/$FUSION_EXECUTABLE_NAME" "$repository_root"
verify_release_track "$staged_bundle" "$track"
stage_updater_payload "$staged_bundle" "$app_root/.build/updater-module-cache"
stage_node_runtime "$staged_bundle"
"$app_root/script/package_remote_helper.sh" --stage "$staged_bundle"
"$app_root/script/verify_spotlight_candidate.sh" --bundle "$staged_bundle"
/usr/bin/python3 -B "$app_root/script/verify_macos_sdk.py" "$staged_bundle" "$SDKROOT"
/usr/bin/python3 -B "$app_root/script/check_bundle_paths.py" "$staged_bundle" --build-root "$repository_root" --unsigned-mac-app
node "$repository_root/scripts/check-public-mastra-output.mjs" --unsigned-mac-app "$staged_bundle"
sign_bundle_payload "$staged_bundle" "$codesign_identity"
notice_evidence="$candidate_parent/third-party-notices-$version-$build$candidate_suffix-evidence.md"
assert_new_path "$notice_evidence"
node "$repository_root/scripts/generate-third-party-notices.mjs" \
  --bundle "$staged_bundle" --lock-file "$repository_root/package-lock.json" \
  --output "$repository_root/THIRD-PARTY-NOTICES.md" --evidence-output "$notice_evidence" --verify
"$app_root/script/verify_spotlight_candidate.sh" --signed-bundle "$staged_bundle"
/usr/bin/python3 -B "$app_root/script/check_bundle_paths.py" "$staged_bundle" --build-root "$repository_root" --signed-mac-app
node "$repository_root/scripts/check-public-mastra-output.mjs" --signed-mac-app "$staged_bundle"

assert_new_path "$staged_archive"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$staged_bundle" "$staged_archive"
[[ -f "$staged_archive" && ! -L "$staged_archive" && -s "$staged_archive" ]] || \
  packaging_fail "candidate archive was not created as a regular nonempty file"

# mkdir and link are no-replace publication primitives. Nothing is written
# through a preexisting final candidate or archive path.
/bin/mkdir "$candidate_root"
candidate_root_owned=1
assert_real_directory_chain "$candidate_root"
assert_new_path "$app_bundle"
/bin/mv "$staged_bundle" "$app_bundle"
/bin/ln "$staged_archive" "$archive"
archive_owned=1
[[ -f "$archive" && ! -L "$archive" ]] || packaging_fail "archive publication failed"
"$app_root/script/verify_spotlight_candidate.sh" --signed-bundle "$app_bundle"
/usr/bin/python3 -B "$app_root/script/verify_macos_sdk.py" "$app_bundle" "$SDKROOT"
candidate_root_owned=0
archive_owned=0

/usr/bin/trash "$staged_archive"
/bin/rmdir "$temporary_root"
trap - EXIT

printf 'Candidate app: %s\n' "$app_bundle"
printf 'Candidate archive: %s\n' "$archive"
printf 'Required install path: %s (this script did not install or launch it)\n' "$FUSION_INSTALL_PATH"
printf 'Installed acceptance: %s --installed\n' "$app_root/script/verify_spotlight_candidate.sh"
/usr/bin/shasum -a 256 "$archive"
