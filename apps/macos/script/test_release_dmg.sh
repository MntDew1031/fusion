#!/bin/bash
set -euo pipefail

[[ $# -eq 1 && "$1" == /* && -f "$1" && ! -L "$1" ]] || {
  printf 'Usage: %s /absolute/path/to/Fusion-1.0.0.dmg\n' "$0" >&2
  exit 64
}

scratch="$(/usr/bin/mktemp -d /private/tmp/fusion-release-dmg-test.XXXXXX)"
mount="$scratch/volume"
/bin/mkdir "$mount"
attached=false
cleanup() {
  if [[ "$attached" == true ]]; then
    /usr/bin/hdiutil detach "$mount" >/dev/null || return 1
  fi
  /usr/bin/trash "$scratch"
}
trap cleanup EXIT

/usr/bin/hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$1" >/dev/null
attached=true
[[ -d "$mount/Fusion.app" && ! -L "$mount/Fusion.app" ]] || {
  printf 'DMG is missing its Fusion.app bundle.\n' >&2
  exit 1
}
[[ -L "$mount/Applications" && "$(/usr/bin/readlink "$mount/Applications")" == /Applications ]] || {
  printf 'DMG must contain an Applications symlink to /Applications.\n' >&2
  exit 1
}
visible=("$mount"/*)
[[ "${#visible[@]}" -eq 2 ]] || {
  printf 'DMG must contain exactly Fusion.app and Applications as visible items.\n' >&2
  exit 1
}
[[ -s "$mount/.DS_Store" ]] || {
  printf 'DMG is missing its Finder layout.\n' >&2
  exit 1
}
[[ "$(/usr/bin/hdiutil imageinfo -plist "$1" | /usr/bin/plutil -extract Format raw -)" == UDZO ]] || {
  printf 'DMG must be compressed and read-only.\n' >&2
  exit 1
}
printf 'PASS: Fusion.app and Applications are the two visible items in the compressed DMG.\n'
