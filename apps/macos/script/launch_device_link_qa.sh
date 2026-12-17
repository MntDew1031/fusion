#!/bin/bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
  printf 'Usage: %s <Fusion Chat QA.app> <synthetic fixture UUID>\n' "${0##*/}" >&2
  exit 64
fi

provided_app="$1"
fixture="$2"
[[ "$fixture" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] || {
  printf 'Expected the synthetic fixture UUID.\n' >&2
  exit 64
}

app="$(cd "$provided_app" && pwd -P)"
candidate="${app%/*}"
data_root="$candidate/data"
metadata="$app/Contents/Resources/QAProfile.plist"
executable="$app/Contents/MacOS/FusionMac"
if [[ "$provided_app" != "$app" || "${app##*/}" != "Fusion Chat QA.app" ||
      ! "${candidate##*/}" =~ ^FusionQAProfile-[A-F0-9-]{36}$ ||
      ! -f "$metadata" || -L "$metadata" || ! -x "$executable" || -L "$executable" ]]; then
  printf 'Expected the exact isolated QA candidate path.\n' >&2
  exit 65
fi

if [[ "$(cd "$data_root" && pwd -P)" != "$data_root" ||
      "$(/usr/bin/stat -f '%u:%Lp' "$data_root")" != "$(/usr/bin/id -u):700" ||
      "$(/usr/bin/plutil -extract appRootPath raw "$metadata")" != "$data_root" ||
      "$(/usr/bin/plutil -extract endpoint raw "$metadata")" != "http://127.0.0.1:1/v1" ]] ||
   ! /usr/bin/codesign --verify --deep --strict "$app" ||
   ! LC_ALL=C /usr/bin/grep -aFq 'FUSION_QA_DEVICE_LINK_ID' "$executable"; then
  printf 'Expected a signed device-link QA build with its private data root and inert model endpoint.\n' >&2
  exit 65
fi

# The XD1 launch sandbox blocked macOS from creating app-scoped bookmarks.
# The QA composition restricts sign-in and device relay traffic to 127.0.0.1:3411.
unset FUSION_UPDATE_QA_WORK_ROOT FUSION_UPDATE_QA_INSTALLED_APP
unset FUSION_UPDATE_QA_UPDATER_SCRIPT FUSION_UPDATE_QA_FEED_URL
export HOME="$data_root" CFFIXED_USER_HOME="$data_root" FUSION_QA_DEVICE_LINK_ID="$fixture"
exec "$executable"
