#!/bin/bash
set -euo pipefail

app_root="$(cd "$(/usr/bin/dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=packaging_common.sh
source "$app_root/script/packaging_common.sh"
freeze_packaging_contract

usage() {
  printf 'Usage: %s --app /absolute/Fusion.app --dmg /absolute/Fusion-X.Y.Z.dmg --release-notes TEXT [--track stable|beta]\n' "${0##*/}" >&2
}

[[ ( $# -eq 6 || ( $# -eq 8 && "$7" == --track ) ) && "$1" == --app && "$3" == --dmg && "$5" == --release-notes ]] || {
  usage
  exit 64
}
# The track only chooses the release the DMG is downloaded from. The app is the same.
track=stable
[[ $# -eq 6 ]] || track="$8"
[[ "$track" == stable || "$track" == beta ]] || {
  usage
  exit 64
}

app="$2"
dmg="$4"
release_notes="$6"
version="$FUSION_EXPECTED_VERSION"
build="$FUSION_EXPECTED_BUILD"
expected_dmg_leaf="Fusion-$version.dmg"
expected_manifest_leaf="fusion-macos-update.json"

[[ "$app" == /* && "$dmg" == /* && "$app" != *$'\n'* && "$app" != *$'\r'* && \
   "$dmg" != *$'\n'* && "$dmg" != *$'\r'* ]] || packaging_fail "app and DMG paths must be absolute single-line paths"
assert_real_directory_chain "$app"
verify_packaging_plist "$app/Contents/Info.plist"
verify_packaged_update_feed_plist "$app/Contents/Info.plist"
[[ -f "$dmg" && ! -L "$dmg" && -s "$dmg" ]] || packaging_fail "DMG is missing, symbolic, or empty"
[[ "$(/usr/bin/basename "$dmg")" == "$expected_dmg_leaf" ]] || \
  packaging_fail "DMG name must be exactly $expected_dmg_leaf"
[[ "$(/usr/bin/dirname "$dmg")" != "$app" && "$dmg" != "$app"/* ]] || \
  packaging_fail "DMG cannot be inside the app bundle"

dmg_size="$(/usr/bin/stat -f '%z' "$dmg")"
[[ "$dmg_size" =~ ^[1-9][0-9]{0,11}$ && "$dmg_size" -le 1073741824 ]] || \
  packaging_fail "DMG size is invalid or exceeds the 1 GiB updater limit"
dmg_sha256="$(/usr/bin/shasum -a 256 "$dmg" | /usr/bin/awk '{print $1}')"
[[ "$dmg_sha256" =~ ^[a-f0-9]{64}$ ]] || packaging_fail "DMG SHA-256 is malformed"
minimum_macos="$(packaging_plist_value "$app/Contents/Info.plist" LSMinimumSystemVersion)"
[[ "$minimum_macos" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || \
  packaging_fail "LSMinimumSystemVersion is invalid"

manifest="$(/usr/bin/dirname "$dmg")/$expected_manifest_leaf"
assert_exact_child_path "$(/usr/bin/dirname "$dmg")" "$manifest" "$expected_manifest_leaf"
assert_new_path "$manifest"

/usr/bin/python3 - "$manifest" "$version" "$build" "$FUSION_EFFECTIVE_UPDATE_FEED_URL" "$FUSION_RELEASE_PROFILE" "$FUSION_GITHUB_OWNER" "$dmg_sha256" "$dmg_size" "$minimum_macos" "$release_notes" "$track" <<'PY'
import json
import os
import re
import sys

path, version, build, feed_url, profile, owner, digest, size, minimum_macos, release_notes, track = sys.argv[1:]
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
    raise SystemExit("invalid version")
if not re.fullmatch(r"[1-9][0-9]{0,8}", build):
    raise SystemExit("invalid build")
if profile not in ("private", "public") or feed_url != f"https://github.com/{owner}/fusion/releases/latest/download/fusion-macos-update.json":
    raise SystemExit("feed does not match the configured GitHub owner")
if track not in ("stable", "beta"):
    raise SystemExit("invalid track")
tag = f"fusion-beta-{version}-{build}" if track == "beta" else f"fusion-{version}-{build}"
dmg_url = f"https://github.com/{owner}/fusion/releases/download/{tag}/Fusion-{version}.dmg"
if not re.fullmatch(r"[a-f0-9]{64}", digest) or not re.fullmatch(r"[1-9][0-9]{0,11}", size):
    raise SystemExit("invalid DMG metadata")
if not re.fullmatch(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?", minimum_macos):
    raise SystemExit("invalid minimum macOS version")
if any(ord(character) < 32 and character not in "\n\t" for character in release_notes):
    raise SystemExit("release notes contain a control character")

manifest = {
    "version": version,
    "build": int(build),
    "dmg_url": dmg_url,
    "dmg_sha256": digest,
    "dmg_size": int(size),
    "minimum_macos": minimum_macos,
    "release_notes": release_notes,
}
encoded = json.dumps(manifest, separators=(",", ":"), ensure_ascii=False).encode("utf-8") + b"\n"
if len(encoded) > 65_536:
    raise SystemExit("manifest exceeds the updater's 65536-byte limit")
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
try:
    with os.fdopen(fd, "wb") as target:
        target.write(encoded)
finally:
    pass
PY

manifest_size="$(/usr/bin/stat -f '%z' "$manifest")"
[[ -f "$manifest" && ! -L "$manifest" && "$manifest_size" =~ ^[1-9][0-9]*$ ]] || \
  packaging_fail "manifest was not created as a nonempty regular file"
printf 'Update manifest: %s\n' "$manifest"
printf 'DMG SHA-256: %s\n' "$dmg_sha256"
printf 'DMG size: %s\n' "$dmg_size"
