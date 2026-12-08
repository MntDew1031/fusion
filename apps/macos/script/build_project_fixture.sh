#!/bin/bash
set -euo pipefail
umask 077

mode="${1:---compile-only}"
case "$mode" in
  --compile-only|--build-only|--run|--inspect|--cleanup-inputs) ;;
  *) printf 'Usage: %s [--compile-only|--build-only|--run|--inspect|--cleanup-inputs EXACT_MINTED_ROOT]\n' "$0" >&2; exit 2 ;;
esac

fixture_app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture_bundle="$fixture_app_root/dist/Fusion Project Access Fixture.app"
fixture_binary="$fixture_bundle/Contents/MacOS/FusionProjectAccessFixture"
fixture_support="$fixture_app_root/Support/ProjectAccessFixture"
fixture_input_base="$fixture_app_root/.build/project-access-fixture-inputs"

for fixture_output in "$fixture_app_root/.build" "$fixture_input_base" "$fixture_app_root/dist" \
  "$fixture_bundle" "$fixture_bundle/Contents" "$fixture_bundle/Contents/MacOS" \
  "$fixture_bundle/Contents/Resources" "$fixture_bundle/Contents/Info.plist" "$fixture_binary" \
  "$fixture_bundle/Contents/Resources/FixtureInput.plist" "$fixture_bundle/Contents/Resources/Fixture.entitlements"; do
  [[ ! -L "$fixture_output" ]] || {
    printf 'Refusing symlinked fixture output path.\n' >&2; exit 1;
  }
done

# No killing: the operator must close access and quit before replacement/cleanup.
# This avoids interrupting a probe, and never affects the normal Fusion app.
while read -r fixture_pid; do
  if [[ -n "$fixture_pid" ]] && [[ "$(ps -p "$fixture_pid" -o comm=)" == "$fixture_binary" ]]; then
    printf 'Close access and quit the exact staged fixture before this operation. Nothing was stopped.\n' >&2
    exit 1
  fi
done < <(pgrep -f FusionProjectAccessFixture || true)

if [[ "$mode" == "--cleanup-inputs" ]]; then
  fixture_root="${2:-}"
  fixture_leaf="${fixture_root##*/}"
  fixture_uuid="${fixture_leaf#FusionProjectAccessFixture-}"
  [[ "$fixture_root" == "$fixture_input_base/FusionProjectAccessFixture-$fixture_uuid" &&
     "$fixture_uuid" =~ ^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$ &&
     -d "$fixture_root" && ! -L "$fixture_root" &&
     -f "$fixture_root/.fixture-owner.plist" && ! -L "$fixture_root/.fixture-owner.plist" ]] || {
    printf 'Refusing cleanup: expected an exact minted fixture root and ownership receipt.\n' >&2; exit 1;
  }
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :fixtureID' "$fixture_root/.fixture-owner.plist")" == "$fixture_uuid" &&
     "$(/usr/libexec/PlistBuddy -c 'Print :selectedPath' "$fixture_root/.fixture-owner.plist")" == "$fixture_root/selected" &&
     ! -L "$fixture_root/selected" && ! -L "$fixture_root/unselected" &&
     "$(/usr/bin/stat -f '%d' "$fixture_root/selected")" == "$(/usr/libexec/PlistBuddy -c 'Print :selectedDevice' "$fixture_root/.fixture-owner.plist")" &&
     "$(/usr/bin/stat -f '%i' "$fixture_root/selected")" == "$(/usr/libexec/PlistBuddy -c 'Print :selectedInode' "$fixture_root/.fixture-owner.plist")" ]] || {
    printf 'Refusing cleanup: synthetic root identity or receipt changed.\n' >&2; exit 1;
  }
  # Never recursive deletion. Remove only known empty fixture files and strictly
  # named empty probe files; rmdir refuses any unexpected remaining contents.
  for fixture_file in "$fixture_root/selected/alpha.txt" "$fixture_root/selected/.hidden" "$fixture_root/unselected/sibling.txt"; do
    [[ -f "$fixture_file" && ! -L "$fixture_file" && ! -s "$fixture_file" && "$(/usr/bin/stat -f '%l' "$fixture_file")" == 1 ]] || {
      printf 'Refusing cleanup: a known empty fixture file changed.\n' >&2; exit 1;
    }
  done
  shopt -s nullglob
  for fixture_probe in "$fixture_root/selected"/.fusion-readonly-probe-*; do
    fixture_probe_leaf="${fixture_probe##*/}"
    [[ "$fixture_probe_leaf" =~ ^\.fusion-readonly-probe-[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$ &&
       -f "$fixture_probe" && ! -L "$fixture_probe" && ! -s "$fixture_probe" && "$(/usr/bin/stat -f '%l' "$fixture_probe")" == 1 ]] || {
      printf 'Refusing cleanup: unexpected probe object.\n' >&2; exit 1;
    }
    /bin/rm "$fixture_probe"
  done
  /bin/rm "$fixture_root/selected/alpha.txt" "$fixture_root/selected/.hidden" "$fixture_root/unselected/sibling.txt"
  /bin/rmdir "$fixture_root/selected/nested" "$fixture_root/selected" "$fixture_root/unselected"
  /bin/rm "$fixture_root/.fixture-owner.plist"
  /bin/rmdir "$fixture_root"
  printf 'Removed only the exact synthetic fixture and its empty probes; deletion is not recoverable.\n'
  exit 0
fi

if [[ "$mode" != "--inspect" ]]; then
  swift build --package-path "$fixture_app_root" --build-system native --product FusionProjectAccessFixture
  if [[ "$mode" == "--compile-only" ]]; then
    printf 'Fixture compiled only. No bundle signed, input folders minted, or app launched.\n'
    exit 0
  fi
  fixture_build_dir="$(swift build --package-path "$fixture_app_root" --build-system native --show-bin-path)"
  [[ ! -L "$fixture_app_root/.build" && ! -L "$fixture_input_base" && ! -L "$fixture_app_root/dist" && ! -L "$fixture_bundle" ]] || {
    printf 'Refusing symlinked fixture output directories.\n' >&2; exit 1;
  }
  case "$fixture_app_root/" in
    /tmp/*|/private/tmp/*|/var/folders/*|/private/var/folders/*|*/Library/Containers/*|*/Library/Group\ Containers/*)
      printf 'Invalid denial-test location: use a checkout outside containers and implicit temporary locations.\n' >&2; exit 1 ;;
  esac
  /bin/mkdir -p "$fixture_input_base" "$fixture_bundle/Contents/MacOS" "$fixture_bundle/Contents/Resources"
  [[ ! -L "$fixture_bundle/Contents" && ! -L "$fixture_bundle/Contents/MacOS" && ! -L "$fixture_bundle/Contents/Resources" ]] || exit 1
  fixture_uuid="$(/usr/bin/uuidgen)"
  fixture_root="$fixture_input_base/FusionProjectAccessFixture-$fixture_uuid"
  /bin/mkdir -m 700 "$fixture_root"
  /bin/mkdir -m 700 "$fixture_root/selected" "$fixture_root/selected/nested" "$fixture_root/unselected"
  /usr/bin/touch "$fixture_root/selected/alpha.txt" "$fixture_root/selected/.hidden" "$fixture_root/unselected/sibling.txt"
  fixture_receipt="$fixture_root/.fixture-owner.plist"
  /usr/bin/plutil -create xml1 "$fixture_receipt"
  /usr/bin/plutil -insert fixtureID -string "$fixture_uuid" "$fixture_receipt"
  /usr/bin/plutil -insert selectedPath -string "$fixture_root/selected" "$fixture_receipt"
  /usr/bin/plutil -insert selectedDevice -string "$(/usr/bin/stat -f '%d' "$fixture_root/selected")" "$fixture_receipt"
  /usr/bin/plutil -insert selectedInode -string "$(/usr/bin/stat -f '%i' "$fixture_root/selected")" "$fixture_receipt"
  /usr/bin/install -m 755 "$fixture_build_dir/FusionProjectAccessFixture" "$fixture_binary"
  /usr/bin/install -m 644 "$fixture_support/Info.plist" "$fixture_bundle/Contents/Info.plist"
  /usr/bin/install -m 644 "$fixture_support/Fixture.entitlements" "$fixture_bundle/Contents/Resources/Fixture.entitlements"
  /usr/bin/install -m 600 "$fixture_receipt" "$fixture_bundle/Contents/Resources/FixtureInput.plist"
  /usr/bin/plutil -lint "$fixture_bundle/Contents/Info.plist" "$fixture_bundle/Contents/Resources/FixtureInput.plist" "$fixture_support/Fixture.entitlements"
  /usr/bin/codesign --force --sign - --entitlements "$fixture_bundle/Contents/Resources/Fixture.entitlements" "$fixture_bundle"
  printf 'Minted input (select only its selected child): %s\n' "$fixture_root"
fi

/usr/bin/codesign --verify --strict "$fixture_bundle"
fixture_inspection="$(/usr/bin/mktemp -d "$fixture_app_root/.build/project-access-signature.XXXXXX")"
/usr/bin/codesign -dvvv --entitlements :- "$fixture_bundle" >"$fixture_inspection/actual.plist" 2>"$fixture_inspection/signature.txt"
/usr/bin/plutil -lint "$fixture_inspection/actual.plist"
/usr/bin/plutil -convert xml1 -o "$fixture_inspection/expected.plist" "$fixture_support/Fixture.entitlements"
/usr/bin/plutil -convert xml1 "$fixture_inspection/actual.plist"
/usr/bin/cmp "$fixture_inspection/expected.plist" "$fixture_inspection/actual.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$fixture_bundle/Contents/Info.plist")" == 'com.obsidian-raven.fusion.mac.project-access-fixture' ]]
/usr/bin/grep -qx 'Identifier=com.obsidian-raven.fusion.mac.project-access-fixture' "$fixture_inspection/signature.txt"
/usr/bin/grep -qx 'Signature=adhoc' "$fixture_inspection/signature.txt"
printf 'Exact fixture signature and three entitlements verified. Evidence: %s\n' "$fixture_inspection"
printf 'This does not prove sandbox runtime enforcement, continuity, notarization, or production wiring.\n'
if [[ "$mode" == "--run" ]]; then
  /usr/bin/open -n "$fixture_bundle"
fi
