#!/bin/bash

packaging_app_root="$(cd "$(/usr/bin/dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
packaging_contract="$packaging_app_root/Support/Packaging.conf"
[[ -f "$packaging_contract" && ! -L "$packaging_contract" ]] || {
  printf 'Fusion packaging check failed: packaging contract is missing or symbolic\n' >&2
  exit 1
}
# Only the staged updater contract supplies this pin.
unset FUSION_UPDATER_BETA_NETWORK_SHA256
# shellcheck source=../Support/Packaging.conf
source "$packaging_contract"

packaging_fail() {
  printf 'Fusion packaging check failed: %s\n' "$1" >&2
  exit 1
}

freeze_packaging_contract() {
  [[ "$FUSION_APP_BUNDLE_NAME" == "Fusion.app" ]] || packaging_fail "unexpected app bundle name"
  [[ "$FUSION_BUNDLE_IDENTIFIER" == "com.obsidian-raven.fusion.mac.app" ]] || \
    packaging_fail "unexpected bundle identifier"
  [[ "$FUSION_EXECUTABLE_NAME" == "FusionMac" ]] || packaging_fail "unexpected executable name"
  [[ "$FUSION_INSTALL_PATH" == "/Applications/Fusion.app" ]] || \
    packaging_fail "unexpected install path"
  [[ "$FUSION_EXPECTED_VERSION" == "1.0.0" ]] || packaging_fail "unexpected candidate version"
  [[ "$FUSION_EXPECTED_BUILD" == "536" ]] || packaging_fail "unexpected candidate build"
  [[ "$FUSION_GITHUB_OWNER" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ &&
     "$FUSION_GITHUB_OWNER" != *--* ]] || packaging_fail "invalid GitHub owner"
  [[ "$FUSION_UPDATE_FEED_URL" == "https://github.com/$FUSION_GITHUB_OWNER/fusion/releases/latest/download/fusion-macos-update.json" ]] || \
    packaging_fail "stable update feed must match the configured GitHub owner"
  FUSION_RELEASE_PROFILE="${FUSION_RELEASE_PROFILE-public}"
  case "$FUSION_RELEASE_PROFILE" in
    private) FUSION_EFFECTIVE_UPDATE_FEED_URL="$FUSION_UPDATE_FEED_URL" ;;
    public) FUSION_EFFECTIVE_UPDATE_FEED_URL="$FUSION_UPDATE_FEED_URL" ;;
    *) packaging_fail "release profile must be private or public" ;;
  esac
  validate_update_feed_url "$FUSION_EFFECTIVE_UPDATE_FEED_URL" || \
    packaging_fail "profile-derived update feed URL is invalid"

  if declare -F packaging_freeze_extra_feeds >/dev/null; then packaging_freeze_extra_feeds; fi

  readonly FUSION_APP_BUNDLE_NAME FUSION_BUNDLE_IDENTIFIER FUSION_EXECUTABLE_NAME
  readonly FUSION_INSTALL_PATH FUSION_EXPECTED_VERSION FUSION_EXPECTED_BUILD
  readonly FUSION_LOCAL_NETWORK_USAGE_DESCRIPTION
  readonly FUSION_UPDATE_FEED_URL FUSION_GITHUB_OWNER FUSION_RELEASE_PROFILE FUSION_EFFECTIVE_UPDATE_FEED_URL
}

packaging_plist_value() {
  /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true
}

validate_update_feed_url() {
  /usr/bin/python3 - "$1" <<'PY'
import re
import sys
from urllib.parse import urlsplit

raw = sys.argv[1]
if any(character.isspace() or ord(character) < 32 for character in raw):
    raise SystemExit(1)
try:
    url = urlsplit(raw)
    port = url.port
except ValueError:
    raise SystemExit(1)
gitea = re.fullmatch(r"/api/v1/repos/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/releases/latest", url.path)
direct = re.fullmatch(r"/(?:[A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+\.json", url.path)
if (not raw.startswith("https://") or "?" in raw or "#" in raw or
        url.scheme != "https" or not url.hostname or
        not re.fullmatch(r"[A-Za-z0-9.-]+", url.hostname) or
        url.username is not None or url.password is not None or
        url.query or url.fragment or url.netloc.endswith(":") or
        (port is not None and port == 0) or
        any(part in (".", "..") for part in url.path.split("/")) or
        not (gitea or direct)):
    raise SystemExit(1)
PY
}

verify_packaged_update_feed_plist() {
  local plist="$1"
  [[ -f "$plist" && ! -L "$plist" ]] || packaging_fail "packaged update feed plist is missing or symbolic"
  [[ "$(packaging_plist_value "$plist" FusionUpdateFeedURL)" == "$FUSION_EFFECTIVE_UPDATE_FEED_URL" ]] || \
    packaging_fail "packaged update feed URL differs from packaging contract"
  if declare -F packaging_verify_extra_feeds >/dev/null; then packaging_verify_extra_feeds "$plist"; fi
}

stamp_update_feed_plist() {
  local plist="$1"
  [[ -f "$plist" && ! -L "$plist" ]] || packaging_fail "update feed plist is missing or symbolic"
  [[ "$(packaging_plist_value "$plist" FusionUpdateFeedURL)" == FUSION_UPDATE_FEED_URL_BUILD_PLACEHOLDER ]] || \
    packaging_fail "update feed plist lacks the build placeholder"
  /usr/libexec/PlistBuddy -c "Set :FusionUpdateFeedURL $FUSION_EFFECTIVE_UPDATE_FEED_URL" "$plist" || \
    packaging_fail "cannot stamp update feed URL"
  if declare -F packaging_stamp_extra_feeds >/dev/null; then packaging_stamp_extra_feeds "$plist"; fi
  verify_packaged_update_feed_plist "$plist"
}

exact_value_matches() {
  [[ $# -eq 2 && "$1" == "$2" ]]
}

exact_path_in_lines() {
  local expected="$1"
  local lines="$2"
  local line

  while IFS= read -r line; do
    [[ "$line" == "$expected" ]] && return 0
  done <<<"$lines"
  return 1
}

stamp_build_track_plist() {
  /usr/bin/python3 -B "$packaging_app_root/script/verify_release_build.py" --stamp --plist "$1" --track "$2" ||
    packaging_fail "cannot stamp the package build track"
}

verify_build_track_plist() {
  /usr/bin/python3 -B "$packaging_app_root/script/verify_release_build.py" --plist "$1" --track "$2" ||
    packaging_fail "package build track or network declarations do not match"
}

verify_release_track() {
  /usr/bin/python3 -B "$packaging_app_root/script/verify_release_build.py" --track "$2" \
    --plist "$1/Contents/Info.plist" --executable "$1/Contents/MacOS/$FUSION_EXECUTABLE_NAME" --bundle "$1" ||
    packaging_fail "release executable or plist does not match the package track"
}

verify_package_network() {
  local plist="$1" track digest
  # Source templates and previously issued packages have no track.
  track=stable
  if /usr/bin/plutil -type FusionBuildTrack "$plist" >/dev/null 2>&1; then
    track="$(/usr/bin/plutil -extract FusionBuildTrack raw -expect string "$plist")" ||
      packaging_fail "invalid build track"
  fi
  case "$track" in
    stable)
      [[ "$(packaging_plist_value "$plist" NSLocalNetworkUsageDescription)" == "$FUSION_LOCAL_NETWORK_USAGE_DESCRIPTION" ]] ||
        packaging_fail "NSLocalNetworkUsageDescription must explain configured self-hosted model access"
      if /usr/bin/plutil -type NSBonjourServices "$plist" >/dev/null 2>&1; then
        packaging_fail "unexpected Bonjour declarations"
      fi ;;
    beta)
      # The installed updater can accept either channel. Its signed contract
      # pins the exact incoming Beta values without shipping the Beta copy,
      # discovery names, or a Python dependency in the updater.
      if [[ -n "${FUSION_UPDATER_BETA_NETWORK_SHA256:-}" ]]; then
        [[ "$(/usr/bin/plutil -extract NSBonjourServices raw -expect array "$plist")" == 2 ]] ||
          packaging_fail "wrong number of network services"
        digest="$( {
          /usr/bin/plutil -extract NSLocalNetworkUsageDescription raw -expect string "$plist"
          /usr/bin/plutil -extract NSBonjourServices.0 raw -expect string "$plist"
          /usr/bin/plutil -extract NSBonjourServices.1 raw -expect string "$plist"
        } | /usr/bin/shasum -a 256 )"
        [[ "${digest%% *}" == "$FUSION_UPDATER_BETA_NETWORK_SHA256" ]] || packaging_fail "incorrect Beta network declarations"
      else
        verify_build_track_plist "$plist" beta
      fi ;;
    *) packaging_fail "unexpected package build track" ;;
  esac
}

verify_packaging_plist() {
  local plist="$1"

  [[ -f "$plist" && ! -L "$plist" ]] || packaging_fail "Info.plist is missing or symbolic"
  /usr/bin/plutil -lint "$plist" >/dev/null
  [[ "$(packaging_plist_value "$plist" CFBundlePackageType)" == "APPL" ]] || \
    packaging_fail "CFBundlePackageType must be APPL"
  [[ "$(packaging_plist_value "$plist" CFBundleExecutable)" == "$FUSION_EXECUTABLE_NAME" ]] || \
    packaging_fail "CFBundleExecutable must be $FUSION_EXECUTABLE_NAME"
  [[ "$(packaging_plist_value "$plist" CFBundleIdentifier)" == "$FUSION_BUNDLE_IDENTIFIER" ]] || \
    packaging_fail "CFBundleIdentifier changed from $FUSION_BUNDLE_IDENTIFIER"
  [[ "$(packaging_plist_value "$plist" CFBundleIconFile)" == "Fusion.icns" ]] || \
    packaging_fail "CFBundleIconFile must be exactly Fusion.icns"
  [[ "$(packaging_plist_value "$plist" CFBundleIconName)" == "Fusion" ]] || \
    packaging_fail "CFBundleIconName must be exactly Fusion"
  [[ "$(packaging_plist_value "$plist" CFBundleName)" == "Fusion" ]] || \
    packaging_fail "CFBundleName must be exactly Fusion"
  [[ "$(packaging_plist_value "$plist" CFBundleDisplayName)" == "Fusion" ]] || \
    packaging_fail "CFBundleDisplayName must be exactly Fusion"
  [[ "$(packaging_plist_value "$plist" NSPrincipalClass)" == "NSApplication" ]] || \
    packaging_fail "NSPrincipalClass must be NSApplication"
  [[ "$(packaging_plist_value "$plist" LSBackgroundOnly)" == "false" ]] || \
    packaging_fail "LSBackgroundOnly must be explicitly false"
  [[ "$(packaging_plist_value "$plist" LSUIElement)" == "false" ]] || \
    packaging_fail "LSUIElement must be explicitly false"
  [[ "$(packaging_plist_value "$plist" CFBundleShortVersionString)" == "$FUSION_EXPECTED_VERSION" ]] || \
    packaging_fail "CFBundleShortVersionString must be exactly $FUSION_EXPECTED_VERSION"
  [[ "$(packaging_plist_value "$plist" CFBundleVersion)" == "$FUSION_EXPECTED_BUILD" ]] || \
    packaging_fail "CFBundleVersion must be exactly $FUSION_EXPECTED_BUILD"
  verify_package_network "$plist"
  [[ "$(packaging_plist_value "$plist" NSAppTransportSecurity:NSAllowsLocalNetworking)" == "true" ]] || \
    packaging_fail "NSAllowsLocalNetworking must permit configured local model servers"
}

assert_real_directory_chain() {
  local path="$1"
  local remainder component current=""

  [[ "$path" == /* ]] || packaging_fail "directory path is not absolute: $path"
  remainder="${path#/}"
  current="/"
  while [[ -n "$remainder" ]]; do
    if [[ "$remainder" == */* ]]; then
      component="${remainder%%/*}"
      remainder="${remainder#*/}"
    else
      component="$remainder"
      remainder=""
    fi
    [[ -n "$component" && "$component" != "." && "$component" != ".." ]] || \
      packaging_fail "invalid directory component in $path"
    current="${current%/}/$component"
    [[ ! -L "$current" ]] || packaging_fail "symbolic directory component: $current"
    [[ -d "$current" ]] || packaging_fail "directory component is missing or not a directory: $current"
  done
}

ensure_real_directory() {
  local path="$1"
  local parent

  [[ "$path" == /* ]] || packaging_fail "directory path is not absolute: $path"
  [[ ! -L "$path" ]] || packaging_fail "refusing symbolic directory: $path"
  if [[ -e "$path" ]]; then
    assert_real_directory_chain "$path"
    return 0
  fi
  parent="$(/usr/bin/dirname "$path")"
  assert_real_directory_chain "$parent"
  /bin/mkdir "$path"
  assert_real_directory_chain "$path"
}

assert_exact_child_path() {
  local root="$1"
  local candidate="$2"
  local leaf="$3"
  local physical_root

  [[ -n "$leaf" && "$leaf" != "." && "$leaf" != ".." && "$leaf" != */* ]] || \
    packaging_fail "invalid child name: $leaf"
  assert_real_directory_chain "$root"
  physical_root="$(cd "$root" && pwd -P)"
  [[ "$candidate" == "$physical_root/$leaf" ]] || \
    packaging_fail "path escapes its physical packaging root: $candidate"
}

assert_new_path() {
  local path="$1"
  local parent

  parent="$(/usr/bin/dirname "$path")"
  assert_real_directory_chain "$parent"
  [[ ! -e "$path" && ! -L "$path" ]] || packaging_fail "path already exists or is symbolic: $path"
}

make_new_directory() {
  local path="$1"
  assert_new_path "$path"
  /bin/mkdir "$path"
  assert_real_directory_chain "$path"
}

install_new_regular_file() {
  local source="$1"
  local destination="$2"
  local mode="$3"

  [[ -f "$source" && ! -L "$source" ]] || packaging_fail "source is missing or symbolic: $source"
  assert_new_path "$destination"
  /usr/bin/install -m "$mode" "$source" "$destination"
  [[ -f "$destination" && ! -L "$destination" ]] || \
    packaging_fail "installed file is not regular: $destination"
}

stage_updater_packaging_contract() {
  local destination="$1" digest
  digest="$(/usr/bin/python3 -B "$packaging_app_root/script/verify_release_build.py" --updater-network-digest)" ||
    packaging_fail "cannot prepare updater network contract"
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || packaging_fail "invalid updater network contract"
  assert_new_path "$destination"
  (set -o noclobber
   /usr/bin/awk -v digest="$digest" '
     !/^FUSION_[A-Z_]*UPDATE_FEED_URL=/ && !/^FUSION_GITHUB_OWNER=/ { print }
     END { print "FUSION_UPDATER_BETA_NETWORK_SHA256=" digest }
   ' "$packaging_contract" > "$destination") || packaging_fail "cannot stage updater contract"
  [[ -f "$destination" && ! -L "$destination" && -s "$destination" ]] || \
    packaging_fail "staged updater contract is missing or empty"
  /bin/chmod 644 "$destination"
}

verify_app_icon_file() {
  local icon="$1"

  [[ -f "$icon" && ! -L "$icon" && -s "$icon" ]] || \
    packaging_fail "app icon is missing, symbolic, or empty: $icon"
  /usr/bin/python3 - "$icon" <<'PY' >/dev/null 2>&1 || \
    packaging_fail "app icon is not a complete 16-through-1024 ICNS set: $icon"
import os
import subprocess
import sys
import tempfile

expected = {
    "icon_16x16.png": (16, 16),
    "icon_16x16@2x.png": (32, 32),
    "icon_32x32.png": (32, 32),
    "icon_32x32@2x.png": (64, 64),
    "icon_128x128.png": (128, 128),
    "icon_128x128@2x.png": (256, 256),
    "icon_256x256.png": (256, 256),
    "icon_256x256@2x.png": (512, 512),
    "icon_512x512.png": (512, 512),
    "icon_512x512@2x.png": (1024, 1024),
}

with tempfile.TemporaryDirectory(prefix="fusion-icon-verification-") as root:
    iconset = os.path.join(root, "AppIcon.iconset")
    subprocess.run(
        ["/usr/bin/iconutil", "-c", "iconset", sys.argv[1], "-o", iconset],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if set(os.listdir(iconset)) != set(expected):
        raise SystemExit(1)
    for leaf, (width, height) in expected.items():
        path = os.path.join(iconset, leaf)
        if not os.path.isfile(path) or os.path.islink(path):
            raise SystemExit(1)
        result = subprocess.run(
            ["/usr/bin/sips", "-g", "pixelWidth", "-g", "pixelHeight", path],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
        if f"pixelWidth: {width}" not in result or f"pixelHeight: {height}" not in result:
            raise SystemExit(1)
PY
}

# SwiftTerm's reviewed pin ships the audited source shader. Newer SwiftPM/Xcode
# builds compile it into `Contents/Resources/default.metallib`; older SwiftPM
# builds leave it as a top-level resource. The packaged resource bundle is
# normalized to regular top-level files so SwiftTerm can use the compiled library
# when available and its audited source fallback on every supported toolchain.
readonly FUSION_SWIFTTERM_SHADER_SHA256="5f9f1d64f238821d11e4eda5f33c933d85d4e7f124a2c3bd8a930f8726b2fc12"

verify_terminal_resource_tree() {
  local tree="$1"
  assert_real_directory_chain "$tree"
  [[ -f "$tree/Shaders.metal" && ! -L "$tree/Shaders.metal" && -s "$tree/Shaders.metal" ]] || \
    packaging_fail "SwiftTerm shader resource is missing, symbolic, or empty"
  local invalid
  invalid="$(/usr/bin/find "$tree" ! -type d ! -type f -print)" || \
    packaging_fail "cannot enumerate SwiftTerm resource tree"
  [[ -z "$invalid" ]] || packaging_fail "SwiftTerm resource tree contains a symbolic or special file"
}

verify_terminal_shader_source() {
  local shader="$1"
  [[ -f "$shader" && ! -L "$shader" && -s "$shader" ]] || \
    packaging_fail "SwiftTerm shader source is missing, symbolic, or empty"
  [[ "$(/usr/bin/shasum -a 256 "$shader" | /usr/bin/awk '{print $1}')" == "$FUSION_SWIFTTERM_SHADER_SHA256" ]] || \
    packaging_fail "SwiftTerm shader source differs from the reviewed resource"
}

resolve_terminal_metallib_source() {
  local result_name="$1" tree="$2" candidate
  printf -v "$result_name" '%s' ''
  for candidate in "$tree/default.metallib" "$tree/Contents/Resources/default.metallib"; do
    if [[ -e "$candidate" || -L "$candidate" ]]; then
      [[ -f "$candidate" && ! -L "$candidate" && -s "$candidate" ]] || \
        packaging_fail "SwiftTerm compiled shader is symbolic, special, or empty"
      printf -v "$result_name" '%s' "$candidate"
      return 0
    fi
  done
}

verify_terminal_license() {
  local license="$1"
  [[ -f "$license" && ! -L "$license" ]] || packaging_fail "SwiftTerm license is missing or symbolic"
  [[ "$(/usr/bin/shasum -a 256 "$license" | /usr/bin/awk '{print $1}')" == \
    "0dc6bdd99b652c675586854efcacd59de21e2679d64fcaa20424aeb951df6856" ]] || \
    packaging_fail "SwiftTerm license differs from the complete reviewed license"
}

verify_terminal_bundle_payload() {
  local bundle="$1"
  assert_real_directory_chain "$bundle/Contents/Helpers"
  local helper="$bundle/Contents/Helpers/FusionTerminalBootstrap"
  [[ -f "$helper" && ! -L "$helper" && -x "$helper" && -s "$helper" ]] || \
    packaging_fail "terminal bootstrap is missing, symbolic, empty, or not executable"
  verify_terminal_resource_tree "$bundle/Contents/Resources/SwiftTerm_SwiftTerm.bundle"
  assert_real_directory_chain "$bundle/Contents/Resources/Licenses"
  verify_terminal_license "$bundle/Contents/Resources/Licenses/SwiftTerm-LICENSE.txt"
}

verify_language_service_bundle_payload() {
  local bundle="$1"
  assert_real_directory_chain "$bundle/Contents/Helpers"
  local helper="$bundle/Contents/Helpers/FusionLanguageServiceHelper"
  [[ -f "$helper" && ! -L "$helper" && -x "$helper" && -s "$helper" ]] || \
    packaging_fail "language-service helper is missing, symbolic, empty, or not executable"
}

# Compile the user's layered Galaxy icon before signing; runtime never mutates it.
install_app_icon_assets() {
  local resources="$1" source="$packaging_app_root/Support/Fusion.icon" scratch image
  assert_real_directory_chain "$source"
  scratch="$(/usr/bin/mktemp -d "${TMPDIR:-/private/tmp}/fusion-icon-compile.XXXXXX")"
  if ! /usr/bin/xcrun actool "$source" --compile "$scratch" --platform macosx \
      --target-device mac --minimum-deployment-target 26.0 --app-icon Fusion \
      --output-partial-info-plist "$scratch/Info.plist" >"$scratch/compile.log" 2>&1; then
    /bin/cat "$scratch/compile.log" >&2
    /usr/bin/trash "$scratch"
    packaging_fail "Icon Composer compilation failed"
  fi
  install_new_regular_file "$scratch/Assets.car" "$resources/Assets.car" 644
  /usr/bin/trash "$scratch"
  for image in FusionGalaxyLight FusionGalaxyDark FusionDropsLight FusionDropsDark; do
    install_new_regular_file "$packaging_app_root/Sources/FusionMac/Resources/$image.png" \
      "$resources/$image.png" 644
  done
}

verify_app_icon_assets() {
  local resources="$1" image
  [[ -f "$resources/Assets.car" && ! -L "$resources/Assets.car" && -s "$resources/Assets.car" ]] || \
    packaging_fail "compiled system appearance icons are missing or symbolic"
  for image in FusionGalaxyLight FusionGalaxyDark FusionDropsLight FusionDropsDark; do
    [[ -f "$resources/$image.png" && ! -L "$resources/$image.png" && -s "$resources/$image.png" ]] || \
      packaging_fail "selectable app icon rendition is missing or symbolic"
  done
}

assemble_bundle_payload() {
  [[ $# -eq 10 ]] || packaging_fail "assembly requires app, runtime, plist, terminal helper, resources, shader source, license, language-service helper, and icon"
  local bundle="$1" executable_source="$2" runtime_source="$3" info_plist="$4"
  local terminal_source="$5" terminal_resources="$6" terminal_shader="$7" terminal_license="$8" language_source="$9" icon_source="${10}"
  local root metallib

  verify_packaging_plist "$info_plist"
  verify_app_icon_file "$icon_source"
  [[ -f "$terminal_source" && ! -L "$terminal_source" && -x "$terminal_source" && -s "$terminal_source" ]] || \
    packaging_fail "terminal bootstrap source is missing, symbolic, empty, or not executable"
  [[ -f "$language_source" && ! -L "$language_source" && -x "$language_source" && -s "$language_source" ]] || \
    packaging_fail "language-service helper source is missing, symbolic, empty, or not executable"
  assert_real_directory_chain "$terminal_resources"
  verify_terminal_shader_source "$terminal_shader"
  verify_terminal_license "$terminal_license"
  root="$(/usr/bin/dirname "$bundle")"
  assert_exact_child_path "$root" "$bundle" "$FUSION_APP_BUNDLE_NAME"
  make_new_directory "$bundle"
  make_new_directory "$bundle/Contents"
  make_new_directory "$bundle/Contents/MacOS"
  make_new_directory "$bundle/Contents/Helpers"
  make_new_directory "$bundle/Contents/Resources"
  make_new_directory "$bundle/Contents/Resources/Licenses"
  install_new_regular_file "$executable_source" \
    "$bundle/Contents/MacOS/$FUSION_EXECUTABLE_NAME" 755
  install_new_regular_file "$info_plist" "$bundle/Contents/Info.plist" 644
  stamp_update_feed_plist "$bundle/Contents/Info.plist"
  install_new_regular_file "$runtime_source" \
    "$bundle/Contents/Resources/fusion-native-runtime.cjs" 644
  install_new_regular_file "$icon_source" "$bundle/Contents/Resources/Fusion.icns" 644
  install_app_icon_assets "$bundle/Contents/Resources"
  install_new_regular_file "$packaging_app_root/Sources/FusionMac/Resources/morning-brief-places.json" \
    "$bundle/Contents/Resources/morning-brief-places.json" 644
  verify_app_icon_assets "$bundle/Contents/Resources"
  install_new_regular_file "$terminal_source" \
    "$bundle/Contents/Helpers/FusionTerminalBootstrap" 755
  install_new_regular_file "$language_source" \
    "$bundle/Contents/Helpers/FusionLanguageServiceHelper" 755
  install_new_regular_file "$terminal_license" \
    "$bundle/Contents/Resources/Licenses/SwiftTerm-LICENSE.txt" 644
  install_new_regular_file "$packaging_app_root/../../LICENSE" \
    "$bundle/Contents/Resources/Licenses/Fusion-LICENSE.txt" 644
  install_new_regular_file "$packaging_app_root/../../THIRD-PARTY-NOTICES.md" \
    "$bundle/Contents/Resources/THIRD-PARTY-NOTICES.md" 644
  # Never copy a signed SwiftPM bundle wholesale. Its resource layout differs
  # across supported SwiftPM/Xcode versions and may include a stale nested
  # signature. Install only the reviewed source shader and, when emitted, the
  # regular compiled library into a new resource bundle.
  assert_new_path "$bundle/Contents/Resources/SwiftTerm_SwiftTerm.bundle"
  make_new_directory "$bundle/Contents/Resources/SwiftTerm_SwiftTerm.bundle"
  install_new_regular_file "$terminal_shader" \
    "$bundle/Contents/Resources/SwiftTerm_SwiftTerm.bundle/Shaders.metal" 644
  resolve_terminal_metallib_source metallib "$terminal_resources"
  if [[ -n "$metallib" ]]; then
    install_new_regular_file "$metallib" \
      "$bundle/Contents/Resources/SwiftTerm_SwiftTerm.bundle/default.metallib" 644
  fi
  verify_terminal_bundle_payload "$bundle"
  verify_language_service_bundle_payload "$bundle"
  verify_app_icon_file "$bundle/Contents/Resources/Fusion.icns"
}

stage_updater_payload() {
  local bundle="$1" cache="$2" file target
  local updater="$1/Contents/Resources/Updater"
  make_new_directory "$updater"
  make_new_directory "$updater/script"
  make_new_directory "$updater/Support"
  stage_updater_packaging_contract "$updater/Support/Packaging.conf"
  for file in update_candidate.sh install_candidate.sh packaging_common.sh; do
    install_new_regular_file "$packaging_app_root/script/$file" "$updater/script/$file" 644
  done
  target="$(/usr/bin/uname -m)-apple-macosx14.0"
  compile_atomic_publication_helper "$updater/atomic-publication" "$cache" -target "$target"
  compile_update_helper "$updater/update-helper" "$cache"
}

stage_node_runtime() {
  local updater="$1/Contents/Resources/Updater"
  local distribution=node-v24.22.3-darwin-arm64
  local archive="$packaging_app_root/.build/vendor-node/$distribution.tar.xz"
  local digest

  assert_real_directory_chain "$(/usr/bin/dirname "$archive")"
  [[ -f "$archive" && ! -L "$archive" ]] || packaging_fail "missing pinned Node.js archive: $archive"
  digest="$(/usr/bin/shasum -a 256 < "$archive")"
  [[ "${digest%% *}" == 1d64136c8a43d648d1b3bad10797a4c995b1ca032d2bde8799de43b37f058fe5 ]] || \
    packaging_fail "Node.js archive differs from the signed release manifest"

  # Extract only the two exact members into the already-private bundle staging tree.
  assert_new_path "$updater/fusion-node"
  assert_new_path "$updater/node-LICENSE"
  (umask 077; set -o noclobber
   /usr/bin/tar -xOf "$archive" "$distribution/bin/node" > "$updater/fusion-node"
   /usr/bin/tar -xOf "$archive" "$distribution/LICENSE" > "$updater/node-LICENSE")
  digest="$(/usr/bin/shasum -a 256 < "$updater/fusion-node")"
  [[ "${digest%% *}" == ba7073582822078d8c90bca3facacc46690bc5366fab4b815aeef9148cd6e854 ]] || \
    packaging_fail "Node.js executable differs from the pinned release"
  digest="$(/usr/bin/shasum -a 256 < "$updater/node-LICENSE")"
  [[ "${digest%% *}" == 5888dbb9a1d2b18f2c3e6c5f6af1b39de658372b402a0577b002777f14c62ace ]] || \
    packaging_fail "Node.js license differs from the pinned release"
  /bin/chmod 755 "$updater/fusion-node"
  /bin/chmod 644 "$updater/node-LICENSE"
}

verify_native_helper_signing_identities() {
  local bundle="$1" parent_info helper_info parent_team helper_team entry filename suffix helper
  local helpers=(Helpers/FusionTerminalBootstrap:terminal-bootstrap Helpers/FusionLanguageServiceHelper:language-service)
  if [[ -d "$bundle/Contents/Resources/Updater" ]]; then
    helpers+=(Resources/Updater/atomic-publication:update-publication Resources/Updater/update-helper:update-helper)
    if [[ -e "$bundle/Contents/Resources/Updater/node-LICENSE" || -L "$bundle/Contents/Resources/Updater/node-LICENSE" || \
          -e "$bundle/Contents/Resources/Updater/fusion-node" || -L "$bundle/Contents/Resources/Updater/fusion-node" ]]; then
      [[ -f "$bundle/Contents/Resources/Updater/node-LICENSE" && ! -L "$bundle/Contents/Resources/Updater/node-LICENSE" ]] || \
        packaging_fail "Node.js license must be a regular file"
      helpers+=(Resources/Updater/fusion-node:runtime-node)
    fi
  fi
  parent_info="$(/usr/bin/codesign -d --verbose=4 "$bundle" 2>&1)" || packaging_fail "cannot inspect app signature"
  exact_path_in_lines "Identifier=$FUSION_BUNDLE_IDENTIFIER" "$parent_info" || packaging_fail "app signing identifier differs"
  parent_team="$(/usr/bin/sed -n 's/^TeamIdentifier=//p' <<<"$parent_info")"
  for entry in "${helpers[@]}"; do
    helper="$bundle/Contents/${entry%%:*}"
    filename="${helper##*/}"
    suffix="${entry#*:}"
    [[ -f "$helper" && ! -L "$helper" && -x "$helper" ]] || packaging_fail "$filename must be a regular executable"
    /usr/bin/codesign --verify --strict "$helper" || packaging_fail "$filename signature is invalid"
    helper_info="$(/usr/bin/codesign -d --verbose=4 "$helper" 2>&1)" || \
      packaging_fail "cannot inspect $filename signature"
    exact_path_in_lines "Identifier=$FUSION_BUNDLE_IDENTIFIER.$suffix" "$helper_info" || \
      packaging_fail "$filename signing identifier differs"
    helper_team="$(/usr/bin/sed -n 's/^TeamIdentifier=//p' <<<"$helper_info")"
    if exact_path_in_lines 'Signature=adhoc' "$parent_info"; then
      exact_path_in_lines 'Signature=adhoc' "$helper_info" || packaging_fail "ad hoc app requires ad hoc helper"
    else
      [[ -n "$parent_team" && "$parent_team" != not\ set && "$parent_team" == "$helper_team" ]] || \
        packaging_fail "$filename must have the app signing team"
      if exact_path_in_lines 'Signature=adhoc' "$helper_info"; then
        packaging_fail "team-signed app cannot contain ad hoc helper"
      fi
    fi
  done
}

verify_fusion_developer_id_signature() {
  local code="$1" requirement
  local verification=(/usr/bin/codesign --verify --strict)
  if [[ "${2:-}" == deep ]]; then verification+=(--deep); fi
  requirement='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "TEAMIDTODO"'
  "${verification[@]}" -R "=$requirement" "$code" || \
    packaging_fail "expected team TEAMIDTODO Developer ID Application signature on ${code##*/}"
}

verify_developer_id_runtime_signature() {
  local code="$1" details
  verify_fusion_developer_id_signature "$code"
  details="$(/usr/bin/codesign -d --verbose=4 "$code" 2>&1)" || \
    packaging_fail "cannot inspect ${code##*/} signature"
  /usr/bin/grep -Eq '^CodeDirectory .*flags=0x[[:xdigit:]]+\([^)]*\bruntime\b' <<<"$details" || \
    packaging_fail "hardened runtime is missing on ${code##*/}"
  /usr/bin/grep -Eq '^Timestamp=.' <<<"$details" || \
    packaging_fail "secure signing timestamp is missing on ${code##*/}"
}

sign_fusion_mach_o() {
  local identity="$1" identifier="$2" code="$3"
  shift 3
  if [[ "$identity" == "-" ]]; then
    /usr/bin/codesign --force --sign "$identity" --identifier "$identifier" "$@" "$code"
  else
    /usr/bin/codesign --force --sign "$identity" --options runtime --timestamp \
      --identifier "$identifier" "$@" "$code"
    verify_developer_id_runtime_signature "$code"
  fi
}

sign_bundle_payload() {
  local bundle="$1" identity="$2"
  verify_terminal_bundle_payload "$bundle"
  verify_language_service_bundle_payload "$bundle"
  verify_app_icon_file "$bundle/Contents/Resources/Fusion.icns"
  sign_fusion_mach_o "$identity" "$FUSION_BUNDLE_IDENTIFIER.terminal-bootstrap" "$bundle/Contents/Helpers/FusionTerminalBootstrap"
  sign_fusion_mach_o "$identity" "$FUSION_BUNDLE_IDENTIFIER.language-service" "$bundle/Contents/Helpers/FusionLanguageServiceHelper"
  if [[ -d "$bundle/Contents/Resources/Updater" ]]; then
    sign_fusion_mach_o "$identity" "$FUSION_BUNDLE_IDENTIFIER.update-publication" \
      "$bundle/Contents/Resources/Updater/atomic-publication"
    sign_fusion_mach_o "$identity" "$FUSION_BUNDLE_IDENTIFIER.update-helper" \
      "$bundle/Contents/Resources/Updater/update-helper"
    if [[ -f "$bundle/Contents/Resources/Updater/fusion-node" && ! -L "$bundle/Contents/Resources/Updater/fusion-node" ]]; then
      sign_fusion_mach_o "$identity" "$FUSION_BUNDLE_IDENTIFIER.runtime-node" \
        "$bundle/Contents/Resources/Updater/fusion-node" --entitlements "$packaging_app_root/Support/NodeRuntime.entitlements"
    fi
  fi
  sign_fusion_mach_o "$identity" "$FUSION_BUNDLE_IDENTIFIER" "$bundle" \
    --entitlements "$packaging_app_root/Support/Browser.entitlements"
  /usr/bin/codesign --verify --deep --strict "$bundle"
  verify_native_helper_signing_identities "$bundle"
}

assert_fresh_same_parent_temp() {
  local parent="$1"
  local temporary="$2"
  local required_prefix="$3"
  local physical_parent

  assert_real_directory_chain "$parent"
  physical_parent="$(cd "$parent" && pwd -P)"
  [[ "$(/usr/bin/dirname "$temporary")" == "$physical_parent" ]] || \
    packaging_fail "temporary directory is not in the publication parent"
  [[ "$(/usr/bin/basename "$temporary")" == "$required_prefix"* ]] || \
    packaging_fail "temporary directory has an unexpected name"
  [[ -d "$temporary" && ! -L "$temporary" ]] || \
    packaging_fail "temporary directory is missing or symbolic"
}

compile_packaging_swift_helper() {
  local source="$1"
  local output="$2"
  local module_cache="$3"
  shift 3

  [[ -f "$source" && ! -L "$source" ]] || \
    packaging_fail "packaging helper source is missing or symbolic"
  assert_new_path "$output"
  if [[ ! -e "$module_cache" && ! -L "$module_cache" ]]; then
    make_new_directory "$module_cache"
  else
    assert_real_directory_chain "$module_cache"
  fi
  /usr/bin/xcrun swiftc -module-cache-path "$module_cache" "$@" "$source" -o "$output"
  [[ -f "$output" && ! -L "$output" && -x "$output" ]] || \
    packaging_fail "packaging helper did not compile to a regular executable"
}

compile_atomic_publication_helper() {
  local output="$1"
  local module_cache="$2"
  local source="$packaging_app_root/script/atomic_publication.swift"
  shift 2

  compile_packaging_swift_helper "$source" "$output" "$module_cache" "$@"
}

compile_update_helper() {
  local output="$1" module_cache="$2" source target
  shift 2
  assert_new_path "$output"
  assert_real_directory_chain "$module_cache"
  local sources=("$packaging_app_root"/script/update_helper/*.swift)
  for source in "${sources[@]}"; do
    [[ -f "$source" && ! -L "$source" ]] || packaging_fail "invalid updater helper source"
  done
  target="$(/usr/bin/uname -m)-apple-macosx14.0"
  /usr/bin/xcrun swiftc -swift-version 5 -O -target "$target" \
    -module-cache-path "$module_cache" "$@" "${sources[@]}" -o "$output"
  [[ -f "$output" && ! -L "$output" && -x "$output" ]] || packaging_fail "updater helper did not compile to a regular executable"
}

compile_build_lock_helper() {
  local output="$1"
  local module_cache="$2"
  local source="$packaging_app_root/script/with_build_lock.swift"

  compile_packaging_swift_helper "$source" "$output" "$module_cache"
}

atomic_publication_identity() {
  local helper="$1"
  local path="$2"
  local parent

  [[ -f "$helper" && ! -L "$helper" && -x "$helper" ]] || \
    packaging_fail "atomic publication helper is missing, symbolic, or not executable"
  parent="$(/usr/bin/dirname "$path")"
  assert_real_directory_chain "$parent"
  "$helper" identity "$path"
}

publish_new_directory_exclusively() {
  local helper="$1"
  local source="$2"
  local destination="$3"
  local source_parent destination_parent

  [[ -f "$helper" && ! -L "$helper" && -x "$helper" ]] || \
    packaging_fail "atomic publication helper is missing, symbolic, or not executable"
  source_parent="$(/usr/bin/dirname "$source")"
  destination_parent="$(/usr/bin/dirname "$destination")"
  assert_real_directory_chain "$source_parent"
  assert_real_directory_chain "$destination_parent"

  "$helper" rename-excl "$source" "$destination"
}

swap_validated_directories_atomically() {
  local helper="$1"
  local source="$2"
  local destination="$3"
  local expected_destination_identity="$4"
  local expected_source_identity="${5:-}"
  local source_parent destination_parent

  [[ -f "$helper" && ! -L "$helper" && -x "$helper" ]] || \
    packaging_fail "atomic publication helper is missing, symbolic, or not executable"
  [[ "$expected_destination_identity" == *:* ]] || \
    packaging_fail "validated destination identity is malformed"
  source_parent="$(/usr/bin/dirname "$source")"
  destination_parent="$(/usr/bin/dirname "$destination")"
  assert_real_directory_chain "$source_parent"
  assert_real_directory_chain "$destination_parent"

  local identities=("$expected_destination_identity")
  if [[ -n "$expected_source_identity" ]]; then
    [[ "$expected_source_identity" == *:* ]] || packaging_fail "validated source identity is malformed"
    identities+=("$expected_source_identity")
  fi
  "$helper" rename-swap-exact "$source" "$destination" "${identities[@]}"
}

# Source-only feed stamping is excluded from the installed updater payload.
if [[ -f "$packaging_app_root/script/packaging_update_feeds.sh" &&
      ! -L "$packaging_app_root/script/packaging_update_feeds.sh" ]]; then
  source "$packaging_app_root/script/packaging_update_feeds.sh"
fi
