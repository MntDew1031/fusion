#!/bin/bash

# Canonical Fusion builds need a stable signer so Keychain can recognize updates.
# Isolated test candidates keep their separate explicit ad-hoc signing paths.
resolve_fusion_signing_identity() {
  local identity_file="$1" identity="${FUSION_CODESIGN_IDENTITY:-}"
  if [[ -z "$identity" ]]; then
    [[ -f "$identity_file" && ! -L "$identity_file" ]] || {
      printf 'Configure a stable signing certificate in Support/SigningIdentity.local or FUSION_CODESIGN_IDENTITY (certificate SHA-1).\n' >&2
      return 1
    }
    identity="$(cat "$identity_file")"
  fi
  [[ "$identity" =~ ^[A-Fa-f0-9]{40}$ ]] || {
    printf 'Fusion canonical builds require an exact 40-character certificate SHA-1; ad-hoc signing is not supported.\n' >&2
    return 1
  }
  printf '%s\n' "$identity"
}
