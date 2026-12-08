#!/bin/bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/signing_identity.sh"
scratch="$(mktemp -d /private/tmp/fusion-signing-identity.XXXXXX)"
trap 'rm -rf "$scratch"' EXIT
unset FUSION_CODESIGN_IDENTITY
expect_rejected() {
  if resolve_fusion_signing_identity "$1" >"$scratch/output" 2>"$scratch/error"; then
    printf 'Unexpected signing identity acceptance\n' >&2; exit 1
  fi
  [[ ! -s "$scratch/output" && -s "$scratch/error" ]] || exit 1
}
expect_rejected "$scratch/missing"
printf '%s\n' '-' >"$scratch/identity"
expect_rejected "$scratch/identity"
printf '%s\n' '0000000000000000000000000000000000000001' >"$scratch/identity"
[[ "$(resolve_fusion_signing_identity "$scratch/identity")" == 0000000000000000000000000000000000000001 ]] || exit 1
ln -s "$scratch/identity" "$scratch/link"
expect_rejected "$scratch/link"
printf '%s\n' '0000000000000000000000000000000000000001' 'extra' >"$scratch/identity"
expect_rejected "$scratch/identity"
export FUSION_CODESIGN_IDENTITY='0000000000000000000000000000000000000002'
[[ "$(resolve_fusion_signing_identity "$scratch/missing")" == 0000000000000000000000000000000000000002 ]] || exit 1
export FUSION_CODESIGN_IDENTITY='-'
expect_rejected "$scratch/identity"
printf 'Stable signing identity selection: passed\n'
