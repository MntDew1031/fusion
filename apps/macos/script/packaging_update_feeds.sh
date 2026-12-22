#!/bin/bash
# Build and release validation only; never staged in Updater/script.

packaging_freeze_extra_feeds() {
  # An old packaging input must never turn the local Developer profile into a
  # bundled feed, including in private release builds.
  if declare -p FUSION_DEVELOPER_UPDATE_FEED_URL >/dev/null 2>&1; then
    packaging_fail "developer update feed is local only"
  fi
  [[ "${FUSION_BETA_UPDATE_FEED_URL-}" == "https://github.com/$FUSION_GITHUB_OWNER/fusion/releases/download/macos-beta-latest/fusion-macos-update.json" ]] || \
    packaging_fail "beta update feed must match the configured GitHub owner and channel"
  readonly FUSION_BETA_UPDATE_FEED_URL
}

packaging_verify_extra_feeds() {
  local plist="$1"
  [[ "$(packaging_plist_value "$plist" FusionBetaUpdateFeedURL)" == "$FUSION_BETA_UPDATE_FEED_URL" ]] || \
    packaging_fail "packaged beta feed differs from packaging contract"
  [[ "$(packaging_plist_value "$plist" FusionUpdateGitHubOwner)" == "$FUSION_GITHUB_OWNER" ]] || \
    packaging_fail "packaged GitHub owner differs from packaging contract"
  if /usr/libexec/PlistBuddy -c "Print :FusionDeveloperUpdateFeedURL" "$plist" >/dev/null 2>&1; then
    packaging_fail "packaged developer feed is forbidden"
  fi
}

packaging_stamp_extra_feeds() {
  local plist="$1"
  if /usr/libexec/PlistBuddy -c "Print :FusionBetaUpdateFeedURL" "$plist" >/dev/null 2>&1; then
    packaging_fail "beta feed is already present before stamping"
  fi
  if /usr/libexec/PlistBuddy -c "Print :FusionUpdateGitHubOwner" "$plist" >/dev/null 2>&1; then
    packaging_fail "GitHub owner is already present before stamping"
  fi
  if /usr/libexec/PlistBuddy -c "Print :FusionDeveloperUpdateFeedURL" "$plist" >/dev/null 2>&1; then
    packaging_fail "developer feed is already present before stamping"
  fi
  /usr/libexec/PlistBuddy -c "Add :FusionBetaUpdateFeedURL string $FUSION_BETA_UPDATE_FEED_URL" "$plist" || \
    packaging_fail "cannot stamp beta update feed"
  /usr/libexec/PlistBuddy -c "Add :FusionUpdateGitHubOwner string $FUSION_GITHUB_OWNER" "$plist" || \
    packaging_fail "cannot stamp GitHub owner"
}
