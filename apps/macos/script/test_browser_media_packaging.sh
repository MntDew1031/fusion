#!/bin/bash
# Verify the signed app can reach WebKit's native camera/microphone permission delegate.
set -euo pipefail

[[ $# -eq 1 ]] || { echo "usage: $0 /path/to/Fusion.app" >&2; exit 2; }
bundle="$1"
[[ -d "$bundle" && -f "$bundle/Contents/Info.plist" ]] || { echo "missing app Info.plist: $bundle" >&2; exit 2; }

entitlements="$(mktemp "${TMPDIR:-/tmp}/fusion-browser-media.XXXXXX")"
trap 'rm -f "$entitlements"' EXIT
/usr/bin/codesign -d --entitlements - --xml "$bundle" >"$entitlements" 2>/dev/null || {
  echo "cannot inspect app signature: $bundle" >&2
  exit 1
}

for capability in camera audio-input; do
  key="com.apple.security.device.$capability"
  value="$(/usr/libexec/PlistBuddy -c "Print :$key" "$entitlements" 2>/dev/null || true)"
  [[ "$value" == true ]] || { echo "missing true $key entitlement" >&2; exit 1; }
done

for key in NSCameraUsageDescription NSMicrophoneUsageDescription; do
  value="$(/usr/libexec/PlistBuddy -c "Print :$key" "$bundle/Contents/Info.plist" 2>/dev/null || true)"
  [[ -n "$value" ]] || { echo "missing $key usage description" >&2; exit 1; }
done

echo "Camera and microphone entitlements and usage descriptions verified: $bundle"
