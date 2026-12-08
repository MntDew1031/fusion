#!/bin/bash
set -euo pipefail

builder="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/build_qa_profile.sh"
valid=http://127.0.0.1:18080/v1

expect_rejected_before_build() {
  local name="$1" output
  shift
  if output="$(/bin/bash "$builder" "$@" 2>&1)"; then
    printf 'Custom catalog packaging unexpectedly accepted %s\n' "$name" >&2
    exit 1
  fi
  [[ "$output" == *'Fusion packaging check failed:'* ||
     "$output" == *'QA endpoint has an invalid authority'* ]] || {
    printf 'Custom catalog packaging rejected %s for an unexpected reason: %s\n' "$name" "$output" >&2
    exit 1
  }
  [[ "$output" != *'Minted QA candidate root:'* ]] || exit 1
}

for endpoint in \
  'http://localhost:18080/v1' \
  'http://127.0.0.2:18080/v1' \
  'https://127.0.0.1:18080/v1' \
  'http://127.0.0.1/v1' \
  'http://127.0.0.1:01/v1' \
  'http://127.0.0.1:65536/v1' \
  'http://127.0.0.1:18080/other/v1'; do
  expect_rejected_before_build "$endpoint" --endpoint "$endpoint" --custom-catalog
done
for mode in --fake-model --visual-preview --offline-workflow --chatgpt-catalog; do
  expect_rejected_before_build "$mode" --endpoint "$valid" --custom-catalog "$mode"
done
expect_rejected_before_build migration --endpoint "$valid" --custom-catalog --migration-crash-checkpoint temporarySynced
expect_rejected_before_build duplicate --endpoint "$valid" --custom-catalog --custom-catalog

printf 'Custom catalog prebuild packaging guards passed.\n'
