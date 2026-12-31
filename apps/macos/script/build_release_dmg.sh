#!/bin/bash
set -euo pipefail

app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$app_root/script/packaging_common.sh"
freeze_packaging_contract

[[ $# -eq 2 && "$1" == /* && "$2" == /* ]] || {
  printf 'Usage: %s /absolute/path/to/Fusion.app /absolute/path/to/Fusion-%s.dmg\n' "$0" "$FUSION_EXPECTED_VERSION" >&2
  exit 64
}
app="$1"
output="$2"
parent="$(/usr/bin/dirname "$output")"
asset="Fusion-$FUSION_EXPECTED_VERSION.dmg"
[[ "${app##*/}" == "$FUSION_APP_BUNDLE_NAME" ]] || packaging_fail "expected the Fusion app bundle"
assert_real_directory_chain "$app"
verify_packaging_plist "$app/Contents/Info.plist"
verify_packaged_update_feed_plist "$app/Contents/Info.plist"
verify_release_track "$app" "$(packaging_plist_value "$app/Contents/Info.plist" FusionBuildTrack)"
/usr/bin/python3 -B "$app_root/script/check_bundle_paths.py" "$app" --signed-mac-app
node "$app_root/../../scripts/check-public-mastra-output.mjs" --signed-mac-app "$app"
assert_exact_child_path "$parent" "$output" "$asset"
[[ "$output" != "$app/"* ]] || packaging_fail "DMG output must be outside the app bundle"
assert_new_path "$output"

scratch="$(/usr/bin/mktemp -d "$parent/.fusion-release-dmg.XXXXXX")"
device=""
cleanup() {
  if [[ -n "$device" ]]; then
    /usr/bin/hdiutil detach "$device" >/dev/null || {
      printf 'DMG staging retained at %s because its volume could not eject.\n' "$scratch" >&2
      return 1
    }
  fi
  /usr/bin/trash "$scratch"
}
trap cleanup EXIT

/bin/mkdir "$scratch/payload"
/usr/bin/ditto "$app" "$scratch/payload/$FUSION_APP_BUNDLE_NAME"
/usr/bin/hdiutil create -fs HFS+ -format UDRW -volname Fusion -srcfolder "$scratch/payload" "$scratch/writable.dmg" >/dev/null
/usr/bin/hdiutil attach -readwrite -noautoopen -plist "$scratch/writable.dmg" > "$scratch/attachment.plist"
device="$(/usr/libexec/PlistBuddy -c 'Print :system-entities:0:dev-entry' "$scratch/attachment.plist")"
volume="$(/usr/libexec/PlistBuddy -c 'Print :system-entities' "$scratch/attachment.plist" |
  /usr/bin/sed -n 's/^ *mount-point = //p')"
[[ "$device" =~ ^/dev/disk[0-9]+(s[0-9]+)?$ && "$volume" == /Volumes/Fusion* && -d "$volume" ]] ||
  packaging_fail "could not identify the mounted Finder volume"
/bin/ln -s /Applications "$volume/Applications"

/usr/bin/osascript - "$volume" <<'APPLESCRIPT'
on run arguments
    set imageRoot to (POSIX file (item 1 of arguments)) as alias
    with timeout of 30 seconds
        tell application "Finder"
            set imageDisk to disk "Fusion"
            if (imageDisk as alias) is not imageRoot then error "Finder selected a different volume"
            tell imageDisk
                open
                set current view of container window to icon view
                set toolbar visible of container window to false
                set statusbar visible of container window to false
                tell icon view options of container window
                    set arrangement to not arranged
                    set icon size to 112
                end tell
                set position of item "Fusion.app" to {155, 135}
                set position of item "Applications" to {405, 135}
                set bounds of container window to {140, 140, 700, 460}
                update without registering applications
                delay 2
                close container window
            end tell
        end tell
    end timeout
end run
APPLESCRIPT

# Finder saves the layout asynchronously after the window closes.
for attempt in {1..30}; do
  [[ ! -s "$volume/.DS_Store" ]] || break
  /bin/sleep 0.2
done
[[ -s "$volume/.DS_Store" ]] || packaging_fail "Finder did not save the disk image layout"
/usr/bin/hdiutil detach "$device" >/dev/null
device=""
/usr/bin/hdiutil convert "$scratch/writable.dmg" -format UDZO -o "$scratch/$asset" >/dev/null
assert_new_path "$output"
/bin/ln "$scratch/$asset" "$output"
printf 'Release DMG: %s\n' "$output"
