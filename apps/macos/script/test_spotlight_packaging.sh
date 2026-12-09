#!/bin/bash
set -euo pipefail

app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
packaging_common="$app_root/script/packaging_common.sh"
# shellcheck source=packaging_common.sh
source "$packaging_common"
freeze_packaging_contract
"$app_root/script/test_custom_catalog_packaging.sh"
verifier="$app_root/script/verify_spotlight_candidate.sh"
developer_builder="$app_root/script/build_and_run.sh"
scratch="$(/usr/bin/mktemp -d /private/tmp/fusion-spotlight-packaging.XXXXXX)"
lock_descendant_pid=""
cancellation_supervisor_pid=""
cancellation_child_pid=""
cancellation_descendant_pid=""
relay_auth_supervisor_pid=""
relay_auth_child_pid=""
concurrent_pid_a=""

cleanup_lock_descendant() {
  if [[ "$lock_descendant_pid" =~ ^[0-9]+$ ]]; then
    /bin/kill "$lock_descendant_pid" 2>/dev/null || true
    for _ in {1..100}; do
      /bin/kill -0 "$lock_descendant_pid" 2>/dev/null || break
      /bin/sleep 0.01
    done
    lock_descendant_pid=""
  fi
}

cleanup_cancellation_fixture() {
  local pid
  for pid in "$cancellation_supervisor_pid" "$cancellation_child_pid" \
    "$cancellation_descendant_pid"; do
    if [[ "$pid" =~ ^[0-9]+$ ]]; then
      /bin/kill -TERM "$pid" 2>/dev/null || true
    fi
  done
  for _ in {1..100}; do
    local any_alive="false"
    for pid in "$cancellation_supervisor_pid" "$cancellation_child_pid" \
      "$cancellation_descendant_pid"; do
      if [[ "$pid" =~ ^[0-9]+$ ]] && /bin/kill -0 "$pid" 2>/dev/null; then
        any_alive="true"
      fi
    done
    [[ "$any_alive" == "false" ]] && break
    /bin/sleep 0.01
  done
  for pid in "$cancellation_supervisor_pid" "$cancellation_child_pid" \
    "$cancellation_descendant_pid"; do
    if [[ "$pid" =~ ^[0-9]+$ ]]; then
      /bin/kill -KILL "$pid" 2>/dev/null || true
    fi
  done
  if [[ "$cancellation_supervisor_pid" =~ ^[0-9]+$ ]]; then
    wait "$cancellation_supervisor_pid" 2>/dev/null || true
  fi
  cancellation_supervisor_pid=""
  cancellation_child_pid=""
  cancellation_descendant_pid=""
}

cleanup_relay_auth_fixture() {
  local pid
  for pid in "$relay_auth_supervisor_pid" "$relay_auth_child_pid"; do
    if [[ "$pid" =~ ^[0-9]+$ ]]; then
      /bin/kill -TERM "$pid" 2>/dev/null || true
    fi
  done
  for _ in {1..100}; do
    local any_alive="false"
    for pid in "$relay_auth_supervisor_pid" "$relay_auth_child_pid"; do
      if [[ "$pid" =~ ^[0-9]+$ ]] && /bin/kill -0 "$pid" 2>/dev/null; then
        any_alive="true"
      fi
    done
    [[ "$any_alive" == "false" ]] && break
    /bin/sleep 0.01
  done
  for pid in "$relay_auth_supervisor_pid" "$relay_auth_child_pid"; do
    if [[ "$pid" =~ ^[0-9]+$ ]]; then
      /bin/kill -KILL "$pid" 2>/dev/null || true
    fi
  done
  if [[ "$relay_auth_supervisor_pid" =~ ^[0-9]+$ ]]; then
    wait "$relay_auth_supervisor_pid" 2>/dev/null || true
  fi
  relay_auth_supervisor_pid=""
  relay_auth_child_pid=""
}

cleanup() {
  if [[ "$concurrent_pid_a" =~ ^[0-9]+$ ]]; then
    /bin/kill -TERM "$concurrent_pid_a" 2>/dev/null || true
    wait "$concurrent_pid_a" 2>/dev/null || true
    concurrent_pid_a=""
  fi
  cleanup_lock_descendant
  cleanup_cancellation_fixture
  cleanup_relay_auth_fixture
  [[ "$scratch" == /private/tmp/fusion-spotlight-packaging.* ]] || return 1
  /bin/rm -rf "$scratch"
}
trap cleanup EXIT

python3 "$app_root/script/test_candidate_paths.py" --evidence-root "$scratch/candidate-paths"

make_inputs() {
  local root="$1"
  /bin/mkdir "$root"
  /usr/bin/install -m 755 /usr/bin/true "$root/FusionMac"
  /usr/bin/install -m 755 /usr/bin/true "$root/FusionTerminalBootstrap"
  /usr/bin/install -m 755 /usr/bin/true "$root/FusionLanguageServiceHelper"
  /bin/mkdir "$root/SwiftTerm_SwiftTerm.bundle" "$root/SwiftTerm_SwiftTerm.bundle/Contents" "$root/SwiftTerm_SwiftTerm.bundle/Contents/Resources"
  printf 'fixture compiled shader\n' > "$root/SwiftTerm_SwiftTerm.bundle/Contents/Resources/default.metallib"
  /usr/bin/install -m 644 "$app_root/TerminalSpike/renderer/.build-deps/SwiftTerm/Sources/SwiftTerm/Apple/Metal/Shaders.metal" "$root/Shaders.metal"
  /usr/bin/install -m 644 "$app_root/TerminalSpike/renderer/Policy/LICENSE" "$root/LICENSE"
  /usr/bin/install -m 644 /usr/bin/true "$root/runtime.cjs"
  /usr/bin/install -m 644 "$app_root/Support/Fusion.icns" "$root/Fusion.icns"
  /usr/bin/install -m 644 "$app_root/Support/Info.plist" "$root/Info.plist"
}

assemble_test_bundle() {
  local root="$1"
  local inputs="$2"
  assemble_bundle_payload "$root/Fusion.app" "$inputs/FusionMac" \
    "$inputs/runtime.cjs" "$inputs/Info.plist" \
    "$inputs/FusionTerminalBootstrap" "$inputs/SwiftTerm_SwiftTerm.bundle" "$inputs/Shaders.metal" "$inputs/LICENSE" "$inputs/FusionLanguageServiceHelper" \
    "$inputs/Fusion.icns"
}

expect_failure() {
  local description="$1"
  shift
  # Packaging failures deliberately call exit so production scripts stop at the
  # first violated invariant. Isolate the assertion target in a subshell so an
  # expected failure cannot terminate this test runner early.
  if ("$@") >"$scratch/unexpected.stdout" 2>"$scratch/unexpected.stderr"; then
    printf 'Expected failure: %s\n' "$description" >&2
    exit 1
  fi
}

directory_manifest() {
  local root="$1"
  LC_ALL=C /usr/bin/find "$root" -type f -print0 | /usr/bin/sort -z | \
    /usr/bin/xargs -0 /usr/bin/shasum -a 256
}

clone_bundle() {
  local source="$1"
  local destination="$2"
  /bin/mkdir -p "$(/usr/bin/dirname "$destination")"
  /bin/cp -R "$source" "$destination"
}

sentinel="$scratch/sentinel"
/bin/mkdir "$sentinel"
printf 'do not mutate\n' >"$sentinel/value"
sentinel_hash="$(/usr/bin/shasum -a 256 "$sentinel/value")"

inputs="$scratch/inputs"
make_inputs "$inputs"
atomic_publication_helper="$scratch/atomic-publication"
build_lock_helper="$scratch/with-build-lock"
packaging_helper_module_cache="$scratch/swift-module-cache"
compile_atomic_publication_helper \
  "$atomic_publication_helper" "$packaging_helper_module_cache"
compile_build_lock_helper "$build_lock_helper" "$packaging_helper_module_cache"

[[ "$FUSION_APP_BUNDLE_NAME" == "Fusion.app" ]] || exit 1
[[ "$FUSION_BUNDLE_IDENTIFIER" == "com.obsidian-raven.fusion.mac.app" ]] || exit 1
[[ "$FUSION_INSTALL_PATH" == "/Applications/Fusion.app" ]] || exit 1
[[ "$FUSION_EXECUTABLE_NAME" == "FusionMac" ]] || exit 1
[[ "$FUSION_EXPECTED_VERSION" == "1.0.0" ]] || exit 1
[[ "$FUSION_EXPECTED_BUILD" == "468" ]] || exit 1
[[ "$FUSION_LOCAL_NETWORK_USAGE_DESCRIPTION" == "Fusion connects to self-hosted AI model servers that you configure on your local network." ]] || exit 1

symlink_claim_root="$scratch/symlink-publication"
/bin/mkdir "$symlink_claim_root"
symlink_claim_source="$symlink_claim_root/staged.app"
/bin/mkdir "$symlink_claim_source"
printf 'staged\n' >"$symlink_claim_source/identity"
symlink_claim_destination="$symlink_claim_root/Fusion.app"
/bin/ln -s "$sentinel" "$symlink_claim_destination"
expect_failure "exclusive publication to a symlink claim" \
  publish_new_directory_exclusively "$atomic_publication_helper" \
  "$symlink_claim_source" "$symlink_claim_destination"
[[ -d "$symlink_claim_source" && ! -L "$symlink_claim_source" ]] || exit 1
[[ -L "$symlink_claim_destination" ]] || exit 1
[[ "$(/usr/bin/readlink "$symlink_claim_destination")" == "$sentinel" ]] || exit 1
[[ ! -e "$sentinel/staged.app" && ! -L "$sentinel/staged.app" ]] || exit 1
[[ "$(/usr/bin/shasum -a 256 "$sentinel/value")" == "$sentinel_hash" ]] || exit 1

directory_claim_root="$scratch/directory-publication"
/bin/mkdir "$directory_claim_root"
directory_claim_source="$directory_claim_root/staged.app"
directory_claim_destination="$directory_claim_root/Fusion.app"
/bin/mkdir "$directory_claim_source" "$directory_claim_destination"
printf 'staged\n' >"$directory_claim_source/identity"
printf 'claim\n' >"$directory_claim_destination/identity"
expect_failure "exclusive publication to a directory claim" \
  publish_new_directory_exclusively "$atomic_publication_helper" \
  "$directory_claim_source" "$directory_claim_destination"
[[ "$(<"$directory_claim_source/identity")" == "staged" ]] || exit 1
[[ "$(<"$directory_claim_destination/identity")" == "claim" ]] || exit 1
[[ ! -e "$directory_claim_destination/staged.app" ]] || exit 1

late_symlink_root="$scratch/late-symlink-swap"
/bin/mkdir "$late_symlink_root"
late_symlink_source="$late_symlink_root/staged.app"
late_symlink_destination="$late_symlink_root/Fusion.app"
late_symlink_original="$late_symlink_root/original.app"
/bin/mkdir "$late_symlink_source" "$late_symlink_destination"
printf 'staged\n' >"$late_symlink_source/identity"
printf 'original\n' >"$late_symlink_destination/identity"
late_symlink_expected="$(atomic_publication_identity \
  "$atomic_publication_helper" "$late_symlink_destination")"
/bin/mv "$late_symlink_destination" "$late_symlink_original"
/bin/ln -s "$sentinel" "$late_symlink_destination"
expect_failure "symlink claimed a validated swap destination" \
  swap_validated_directories_atomically "$atomic_publication_helper" \
  "$late_symlink_source" "$late_symlink_destination" "$late_symlink_expected"
[[ "$(<"$late_symlink_source/identity")" == "staged" ]] || exit 1
[[ "$(<"$late_symlink_original/identity")" == "original" ]] || exit 1
[[ -L "$late_symlink_destination" ]] || exit 1
[[ "$(/usr/bin/readlink "$late_symlink_destination")" == "$sentinel" ]] || exit 1
[[ "$(/usr/bin/shasum -a 256 "$sentinel/value")" == "$sentinel_hash" ]] || exit 1

late_directory_root="$scratch/late-directory-swap"
/bin/mkdir "$late_directory_root"
late_directory_source="$late_directory_root/staged.app"
late_directory_destination="$late_directory_root/Fusion.app"
late_directory_original="$late_directory_root/original.app"
/bin/mkdir "$late_directory_source" "$late_directory_destination"
printf 'staged\n' >"$late_directory_source/identity"
printf 'original\n' >"$late_directory_destination/identity"
late_directory_expected="$(atomic_publication_identity \
  "$atomic_publication_helper" "$late_directory_destination")"
/bin/mv "$late_directory_destination" "$late_directory_original"
/bin/mkdir "$late_directory_destination"
printf 'late-claim\n' >"$late_directory_destination/identity"
expect_failure "directory claimed a validated swap destination" \
  swap_validated_directories_atomically "$atomic_publication_helper" \
  "$late_directory_source" "$late_directory_destination" "$late_directory_expected"
[[ "$(<"$late_directory_source/identity")" == "staged" ]] || exit 1
[[ "$(<"$late_directory_original/identity")" == "original" ]] || exit 1
[[ "$(<"$late_directory_destination/identity")" == "late-claim" ]] || exit 1

symbolic_lock="$scratch/symbolic-build.lock"
/bin/ln -s "$sentinel/value" "$symbolic_lock"
expect_failure "symbolic advisory lock path" \
  "$build_lock_helper" "$symbolic_lock" /usr/bin/true
[[ -L "$symbolic_lock" ]] || exit 1
[[ "$(/usr/bin/shasum -a 256 "$sentinel/value")" == "$sentinel_hash" ]] || exit 1

descendant_lock_root="$scratch/descendant-build-lock"
/bin/mkdir "$descendant_lock_root"
descendant_lock="$descendant_lock_root/build.lock"
descendant_pid_file="$descendant_lock_root/background-sleep.pid"
"$build_lock_helper" "$descendant_lock" /bin/bash -c '
  /bin/sleep 30 &
  printf "%s\n" "$!" >"$1"
  exit 0
' lock-descendant-worker "$descendant_pid_file"
lock_descendant_pid="$(<"$descendant_pid_file")"
[[ "$lock_descendant_pid" =~ ^[0-9]+$ ]] || exit 1
/bin/kill -0 "$lock_descendant_pid"
"$build_lock_helper" "$descendant_lock" /usr/bin/true
/bin/kill -0 "$lock_descendant_pid"
cleanup_lock_descendant

status_lock="$scratch/status-propagation.lock"
set +e
"$build_lock_helper" "$status_lock" /bin/bash -c 'exit 37'
status_propagation_result=$?
set -e
[[ "$status_propagation_result" -eq 37 ]] || exit 1

cancellation_root="$scratch/cancellation-supervision"
/bin/mkdir "$cancellation_root"
cancellation_lock="$cancellation_root/build.lock"
cancellation_child_pid_file="$cancellation_root/protected-child.pid"
cancellation_descendant_pid_file="$cancellation_root/protected-descendant.pid"
cancellation_child_ready="$cancellation_root/protected-child.ready"
cancellation_descendant_ready="$cancellation_root/protected-descendant.ready"
cancellation_child_stopping="$cancellation_root/protected-child.stopping"
cancellation_descendant_stopping="$cancellation_root/protected-descendant.stopping"
(
  exec "$build_lock_helper" "$cancellation_lock" /bin/bash -c '
    child_pid_file="$1"
    descendant_pid_file="$2"
    child_ready="$3"
    descendant_ready="$4"
    child_stopping="$5"
    descendant_stopping="$6"
    printf "%s\n" "$$" >"$child_pid_file"
    descendant_worker() {
      trap "/usr/bin/touch \"$descendant_stopping\"; /bin/sleep 0.50; exit 0" TERM
      /usr/bin/touch "$descendant_ready"
      while :; do /bin/sleep 0.05; done
    }
    descendant_worker &
    descendant_pid=$!
    printf "%s\n" "$descendant_pid" >"$descendant_pid_file"
    trap "/usr/bin/touch \"$child_stopping\"; exit 143" TERM
    /usr/bin/touch "$child_ready"
    while :; do /bin/sleep 0.05; done
  ' cancellation-worker "$cancellation_child_pid_file" \
    "$cancellation_descendant_pid_file" "$cancellation_child_ready" \
    "$cancellation_descendant_ready" "$cancellation_child_stopping" \
    "$cancellation_descendant_stopping"
) >"$cancellation_root/supervisor.stdout" \
  2>"$cancellation_root/supervisor.stderr" &
cancellation_supervisor_pid=$!
for _ in {1..200}; do
  [[ -e "$cancellation_child_ready" && -e "$cancellation_descendant_ready" ]] && break
  /bin/sleep 0.01
done
[[ -e "$cancellation_child_ready" && -e "$cancellation_descendant_ready" ]] || exit 1
cancellation_child_pid="$(<"$cancellation_child_pid_file")"
cancellation_descendant_pid="$(<"$cancellation_descendant_pid_file")"
[[ "$cancellation_child_pid" =~ ^[0-9]+$ ]] || exit 1
[[ "$cancellation_descendant_pid" =~ ^[0-9]+$ ]] || exit 1
/bin/kill -TERM "$cancellation_supervisor_pid"
for _ in {1..200}; do
  [[ -e "$cancellation_child_stopping" && \
     -e "$cancellation_descendant_stopping" ]] && break
  /bin/sleep 0.01
done
[[ -e "$cancellation_child_stopping" && \
   -e "$cancellation_descendant_stopping" ]] || exit 1
for _ in {1..200}; do
  /bin/kill -0 "$cancellation_child_pid" 2>/dev/null || break
  /bin/sleep 0.01
done
if /bin/kill -0 "$cancellation_child_pid" 2>/dev/null; then
  printf 'Protected direct child did not exit during cancellation.\n' >&2
  exit 1
fi
/bin/kill -0 "$cancellation_descendant_pid"
set +e
"$build_lock_helper" "$cancellation_lock" /usr/bin/true \
  >"$cancellation_root/contender.stdout" \
  2>"$cancellation_root/contender.stderr"
cancellation_contender_status=$?
set -e
[[ "$cancellation_contender_status" -eq 75 ]] || exit 1
set +e
wait "$cancellation_supervisor_pid"
cancellation_supervisor_status=$?
set -e
cancellation_supervisor_pid=""
[[ "$cancellation_supervisor_status" -eq 143 ]] || exit 1
for _ in {1..200}; do
  /bin/kill -0 "$cancellation_descendant_pid" 2>/dev/null || break
  /bin/sleep 0.01
done
if /bin/kill -0 "$cancellation_descendant_pid" 2>/dev/null; then
  printf 'Protected process group outlived its cancelled lock supervisor.\n' >&2
  exit 1
fi
cancellation_child_pid=""
cancellation_descendant_pid=""
"$build_lock_helper" "$cancellation_lock" /usr/bin/true

relay_auth_root="$scratch/relay-shutdown-authentication"
/bin/mkdir "$relay_auth_root"
relay_auth_lock="$relay_auth_root/build.lock"
relay_auth_child_pid_file="$relay_auth_root/protected-child.pid"
relay_auth_ready="$relay_auth_root/protected-child.ready"
relay_auth_stopping="$relay_auth_root/protected-child.stopping"
(
  exec "$build_lock_helper" "$relay_auth_lock" /bin/bash -c '
    child_pid_file="$1"
    ready="$2"
    stopping="$3"
    printf "%s\n" "$$" >"$child_pid_file"
    trap "/usr/bin/touch \"$stopping\"; /bin/sleep 0.50; exit 143" TERM
    /usr/bin/touch "$ready"
    while :; do /bin/sleep 0.05; done
  ' relay-auth-worker "$relay_auth_child_pid_file" "$relay_auth_ready" \
    "$relay_auth_stopping"
) >"$relay_auth_root/supervisor.stdout" \
  2>"$relay_auth_root/supervisor.stderr" &
relay_auth_supervisor_pid=$!
for _ in {1..200}; do
  [[ -e "$relay_auth_ready" ]] && break
  /bin/sleep 0.01
done
[[ -e "$relay_auth_ready" ]] || exit 1
relay_auth_child_pid="$(<"$relay_auth_child_pid_file")"
[[ "$relay_auth_child_pid" =~ ^[0-9]+$ ]] || exit 1
/bin/kill -USR1 "$relay_auth_supervisor_pid"
/bin/sleep 0.10
/bin/kill -0 "$relay_auth_supervisor_pid"
/bin/kill -0 "$relay_auth_child_pid"
/bin/kill -TERM "$relay_auth_supervisor_pid"
for _ in {1..200}; do
  [[ -e "$relay_auth_stopping" ]] && break
  /bin/sleep 0.01
done
[[ -e "$relay_auth_stopping" ]] || exit 1
/bin/kill -0 "$relay_auth_supervisor_pid"
/bin/kill -0 "$relay_auth_child_pid"
set +e
"$build_lock_helper" "$relay_auth_lock" /usr/bin/true \
  >"$relay_auth_root/contender.stdout" \
  2>"$relay_auth_root/contender.stderr"
relay_auth_contender_status=$?
set -e
[[ "$relay_auth_contender_status" -eq 75 ]] || exit 1
set +e
wait "$relay_auth_supervisor_pid"
relay_auth_supervisor_status=$?
set -e
relay_auth_supervisor_pid=""
[[ "$relay_auth_supervisor_status" -eq 143 ]] || exit 1
for _ in {1..200}; do
  /bin/kill -0 "$relay_auth_child_pid" 2>/dev/null || break
  /bin/sleep 0.01
done
if /bin/kill -0 "$relay_auth_child_pid" 2>/dev/null; then
  printf 'Protected child outlived authenticated cancellation supervision.\n' >&2
  exit 1
fi
relay_auth_child_pid=""
"$build_lock_helper" "$relay_auth_lock" /usr/bin/true

concurrent_root="$scratch/concurrent-existing-publication"
/bin/mkdir "$concurrent_root"
concurrent_source_a="$concurrent_root/a.app"
concurrent_source_b="$concurrent_root/b.app"
concurrent_destination="$concurrent_root/Fusion.app"
concurrent_lock="$concurrent_root/build.lock"
/bin/mkdir "$concurrent_source_a" "$concurrent_source_b" "$concurrent_destination"
printf 'a\n' >"$concurrent_source_a/identity"
printf 'b\n' >"$concurrent_source_b/identity"
printf 'old\n' >"$concurrent_destination/identity"
concurrent_expected="$(atomic_publication_identity \
  "$atomic_publication_helper" "$concurrent_destination")"
concurrent_release="$concurrent_root/release"
concurrent_ready="$concurrent_root/ready"
(
  exec "$build_lock_helper" "$concurrent_lock" /bin/bash -c '
    /usr/bin/touch "$1"
    while [[ ! -e "$2" ]]; do /bin/sleep 0.01; done
    exec "$3" rename-swap-exact "$4" "$5" "$6"
  ' publication-worker "$concurrent_ready" "$concurrent_release" \
    "$atomic_publication_helper" "$concurrent_source_a" \
    "$concurrent_destination" "$concurrent_expected"
) >"$scratch/concurrent-a.stdout" 2>"$scratch/concurrent-a.stderr" &
concurrent_pid_a=$!
for _ in {1..100}; do
  [[ -e "$concurrent_ready" ]] && break
  /bin/sleep 0.01
done
[[ -e "$concurrent_ready" ]] || exit 1
set +e
"$build_lock_helper" "$concurrent_lock" "$atomic_publication_helper" \
  rename-swap-exact "$concurrent_source_b" "$concurrent_destination" \
  "$concurrent_expected" >"$scratch/concurrent-b.stdout" 2>"$scratch/concurrent-b.stderr"
concurrent_status_b=$?
set -e
[[ "$concurrent_status_b" -eq 75 ]] || exit 1
[[ "$(<"$concurrent_destination/identity")" == "old" ]] || exit 1
[[ "$(<"$concurrent_source_a/identity")" == "a" ]] || exit 1
[[ "$(<"$concurrent_source_b/identity")" == "b" ]] || exit 1
/usr/bin/touch "$concurrent_release"
wait "$concurrent_pid_a"
concurrent_pid_a=""
[[ "$(<"$concurrent_destination/identity")" == "a" ]] || exit 1
[[ "$(<"$concurrent_source_a/identity")" == "old" ]] || exit 1
[[ "$(<"$concurrent_source_b/identity")" == "b" ]] || exit 1
# This is the interruption boundary: the canonical path is already the new app,
# and the previous app remains only under the first publisher's owned staging root.
[[ -d "$concurrent_destination" && ! -L "$concurrent_destination" ]] || exit 1
"$build_lock_helper" "$concurrent_lock" /usr/bin/true
/usr/bin/grep -Fq \
  'swap_validated_directories_atomically' \
  "$developer_builder"
/usr/bin/grep -Fq \
  'publish_new_directory_exclusively' \
  "$developer_builder"
/usr/bin/grep -Fq \
  'FUSION_PACKAGING_BUILD_LOCK_HELD' \
  "$developer_builder"
if /usr/bin/grep -Eq 'backup_path|\.fusion-previous|/bin/mv.*app_bundle' "$developer_builder"; then
  printf 'The developer builder must not park the canonical app in a sibling path.\n' >&2
  exit 1
fi

valid_root="$scratch/valid"
/bin/mkdir "$valid_root"
assemble_test_bundle "$valid_root" "$inputs"
valid="$valid_root/Fusion.app"
"$verifier" --bundle "$valid" >/dev/null

qa_metadata="$scratch/qa-metadata/Fusion.app"
clone_bundle "$valid" "$qa_metadata"
printf 'private QA fixture\n' >"$qa_metadata/Contents/Resources/QAProfile.plist"
expect_failure "private QA metadata in normal candidate" "$verifier" --bundle "$qa_metadata"

qa_sandbox="$scratch/qa-sandbox/Fusion.app"
clone_bundle "$valid" "$qa_sandbox"
printf 'private QA sandbox\n' >"$qa_sandbox/Contents/Resources/CustomCatalog.sb"
expect_failure "Custom catalog QA sandbox in normal candidate" "$verifier" --bundle "$qa_sandbox"

qa_composition="$scratch/qa-composition/Fusion.app"
clone_bundle "$valid" "$qa_composition"
printf '\nFusion ChatGPT Catalog QA\n' >>"$qa_composition/Contents/MacOS/FusionMac"
expect_failure "catalog QA executable in normal candidate" "$verifier" --bundle "$qa_composition"

custom_catalog="$scratch/custom-catalog/Fusion.app"
clone_bundle "$valid" "$custom_catalog"
printf '\nCustom catalog QA permits only its pinned 127.0.0.1 fixture.\n' >>"$custom_catalog/Contents/MacOS/FusionMac"
expect_failure "Custom catalog QA executable in normal candidate" "$verifier" --bundle "$custom_catalog"

renderer_diagnostic="$scratch/renderer-diagnostic/Fusion.app"
clone_bundle "$valid" "$renderer_diagnostic"
printf '\nbrowser-agent-webcontent-\n' >>"$renderer_diagnostic/Contents/MacOS/FusionMac"
expect_failure "browser renderer diagnostic in normal candidate" "$verifier" --bundle "$renderer_diagnostic"

qa_unreadable="$scratch/qa-unreadable/Fusion.app"
clone_bundle "$valid" "$qa_unreadable"
/bin/chmod 111 "$qa_unreadable/Contents/MacOS/FusionMac"
expect_failure "unreadable QA marker must fail closed" "$verifier" --bundle "$qa_unreadable"
/bin/chmod 755 "$qa_unreadable/Contents/MacOS/FusionMac"
/usr/bin/cmp "$inputs/Fusion.icns" "$valid/Contents/Resources/Fusion.icns"

missing_icon_inputs="$scratch/missing-icon-inputs"
make_inputs "$missing_icon_inputs"
/bin/rm "$missing_icon_inputs/Fusion.icns"
missing_icon_root="$scratch/missing-icon-output"
/bin/mkdir "$missing_icon_root"
expect_failure "missing icon source" assemble_test_bundle "$missing_icon_root" "$missing_icon_inputs"
[[ ! -e "$missing_icon_root/Fusion.app" ]] || exit 1

symbolic_icon_inputs="$scratch/symbolic-icon-inputs"
make_inputs "$symbolic_icon_inputs"
/bin/mv "$symbolic_icon_inputs/Fusion.icns" "$symbolic_icon_inputs/Fusion.icns.saved"
/bin/ln -s "$symbolic_icon_inputs/Fusion.icns.saved" "$symbolic_icon_inputs/Fusion.icns"
symbolic_icon_root="$scratch/symbolic-icon-output"
/bin/mkdir "$symbolic_icon_root"
expect_failure "symbolic icon source" assemble_test_bundle "$symbolic_icon_root" "$symbolic_icon_inputs"
[[ ! -e "$symbolic_icon_root/Fusion.app" ]] || exit 1

empty_icon_inputs="$scratch/empty-icon-inputs"
make_inputs "$empty_icon_inputs"
: > "$empty_icon_inputs/Fusion.icns"
empty_icon_root="$scratch/empty-icon-output"
/bin/mkdir "$empty_icon_root"
expect_failure "empty icon source" assemble_test_bundle "$empty_icon_root" "$empty_icon_inputs"
[[ ! -e "$empty_icon_root/Fusion.app" ]] || exit 1

wrong_format_icon_inputs="$scratch/wrong-format-icon-inputs"
make_inputs "$wrong_format_icon_inputs"
printf 'not an icns file\n' > "$wrong_format_icon_inputs/Fusion.icns"
wrong_format_icon_root="$scratch/wrong-format-icon-output"
/bin/mkdir "$wrong_format_icon_root"
expect_failure "wrong-format icon source" assemble_test_bundle "$wrong_format_icon_root" "$wrong_format_icon_inputs"
[[ ! -e "$wrong_format_icon_root/Fusion.app" ]] || exit 1

incomplete_icon_inputs="$scratch/incomplete-icon-inputs"
make_inputs "$incomplete_icon_inputs"
/bin/rm "$incomplete_icon_inputs/Fusion.icns"
incomplete_iconset="$scratch/Incomplete.iconset"
/bin/mkdir "$incomplete_iconset"
/usr/bin/install -m 644 "$app_root/Support/AppIcon.iconset/icon_512x512.png" \
  "$incomplete_iconset/icon_512x512.png"
/usr/bin/iconutil -c icns "$incomplete_iconset" -o "$incomplete_icon_inputs/Fusion.icns"
incomplete_icon_root="$scratch/incomplete-icon-output"
/bin/mkdir "$incomplete_icon_root"
expect_failure "incomplete icon source" assemble_test_bundle "$incomplete_icon_root" "$incomplete_icon_inputs"
[[ ! -e "$incomplete_icon_root/Fusion.app" ]] || exit 1

misnamed_root="$scratch/misnamed"
/bin/mkdir "$misnamed_root"
expect_failure "path containment for versioned app filename" assemble_bundle_payload \
  "$misnamed_root/Fusion 0.1.40.app" "$inputs/FusionMac" \
  "$inputs/runtime.cjs" "$inputs/Info.plist" \
    "$inputs/FusionTerminalBootstrap" "$inputs/SwiftTerm_SwiftTerm.bundle" "$inputs/Shaders.metal" "$inputs/LICENSE" "$inputs/FusionLanguageServiceHelper" \
    "$inputs/Fusion.icns"
[[ ! -e "$misnamed_root/Fusion 0.1.40.app" ]] || exit 1

for component in bundle Contents MacOS Resources; do
  case "$component" in
    bundle) link="$scratch/symlink-bundle/Fusion.app" ;;
    Contents) link="$scratch/symlink-contents/Fusion.app/Contents" ;;
    MacOS) link="$scratch/symlink-macos/Fusion.app/Contents/MacOS" ;;
    Resources) link="$scratch/symlink-resources/Fusion.app/Contents/Resources" ;;
  esac
  /bin/mkdir -p "$(/usr/bin/dirname "$link")"
  /bin/ln -s "$sentinel" "$link"
  expect_failure "$component staging symlink" make_new_directory "$link"
  [[ "$(/usr/bin/shasum -a 256 "$sentinel/value")" == "$sentinel_hash" ]] || exit 1
done

broken_link="$scratch/broken-symlink/Fusion.app"
/bin/mkdir -p "$(/usr/bin/dirname "$broken_link")"
/bin/ln -s "$scratch/does-not-exist" "$broken_link"
expect_failure "broken staging symlink" make_new_directory "$broken_link"
[[ -L "$broken_link" ]] || exit 1
[[ "$(/usr/bin/shasum -a 256 "$sentinel/value")" == "$sentinel_hash" ]] || exit 1

traversal_root="$scratch/traversal-root"
/bin/mkdir "$traversal_root"
expect_failure "path traversal" assert_exact_child_path \
  "$traversal_root" "$traversal_root/../sentinel/Fusion.app" "Fusion.app"
[[ "$(/usr/bin/shasum -a 256 "$sentinel/value")" == "$sentinel_hash" ]] || exit 1

wrong_version_inputs="$scratch/wrong-version-inputs"
make_inputs "$wrong_version_inputs"
/usr/libexec/PlistBuddy -c 'Set :CFBundleShortVersionString ../escape' \
  "$wrong_version_inputs/Info.plist"
wrong_version_root="$scratch/wrong-version-output"
/bin/mkdir "$wrong_version_root"
expect_failure "wrong or traversing version" assemble_test_bundle \
  "$wrong_version_root" "$wrong_version_inputs"
[[ ! -e "$wrong_version_root/Fusion.app" ]] || exit 1
[[ "$(/usr/bin/shasum -a 256 "$sentinel/value")" == "$sentinel_hash" ]] || exit 1

wrong_build_inputs="$scratch/wrong-build-inputs"
make_inputs "$wrong_build_inputs"
/usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 9' "$wrong_build_inputs/Info.plist"
wrong_build_root="$scratch/wrong-build-output"
/bin/mkdir "$wrong_build_root"
expect_failure "wrong build" assemble_test_bundle "$wrong_build_root" "$wrong_build_inputs"
[[ ! -e "$wrong_build_root/Fusion.app" ]] || exit 1
[[ "$(/usr/bin/shasum -a 256 "$sentinel/value")" == "$sentinel_hash" ]] || exit 1

wrong_version_bundle="$scratch/wrong-version-verifier/Fusion.app"
clone_bundle "$valid" "$wrong_version_bundle"
/usr/libexec/PlistBuddy -c 'Set :CFBundleShortVersionString 0.1.6' \
  "$wrong_version_bundle/Contents/Info.plist"
expect_failure "verifier wrong version" "$verifier" --bundle "$wrong_version_bundle"

wrong_build_bundle="$scratch/wrong-build-verifier/Fusion.app"
clone_bundle "$valid" "$wrong_build_bundle"
/usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 9' \
  "$wrong_build_bundle/Contents/Info.plist"
expect_failure "verifier wrong build" "$verifier" --bundle "$wrong_build_bundle"

expected_executable="/Applications/Fusion.app/Contents/MacOS/FusionMac"
exact_value_matches "$expected_executable" "$expected_executable"
expect_failure "basename-only process match" exact_value_matches \
  "FusionMac" "$expected_executable"
expect_failure "historical app process match" exact_value_matches \
  "/Applications/Fusion Mac 0.1.5 build 8.app/Contents/MacOS/FusionMac" \
  "$expected_executable"
exact_path_in_lines "/Applications/Fusion.app" \
  $'/Applications/Other.app\n/Applications/Fusion.app'
expect_failure "substring Spotlight path match" exact_path_in_lines \
  "/Applications/Fusion.app" $'/Applications/Fusion.app.old\n/Applications/Other.app'

wrong_name="$scratch/wrong-name/Fusion.app"
clone_bundle "$valid" "$wrong_name"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName Fusion Mac' "$wrong_name/Contents/Info.plist"
expect_failure "noncanonical CFBundleName" "$verifier" --bundle "$wrong_name"

wrong_display="$scratch/wrong-display/Fusion.app"
clone_bundle "$valid" "$wrong_display"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName Fusion Mac' "$wrong_display/Contents/Info.plist"
expect_failure "noncanonical CFBundleDisplayName" "$verifier" --bundle "$wrong_display"

wrong_identifier="$scratch/wrong-id/Fusion.app"
clone_bundle "$valid" "$wrong_identifier"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier example.invalid' "$wrong_identifier/Contents/Info.plist"
expect_failure "changed bundle identifier" "$verifier" --bundle "$wrong_identifier"

wrong_icon_name="$scratch/wrong-icon-name/Fusion.app"
clone_bundle "$valid" "$wrong_icon_name"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIconFile Other.icns' "$wrong_icon_name/Contents/Info.plist"
expect_failure "noncanonical CFBundleIconFile" "$verifier" --bundle "$wrong_icon_name"

missing_icon="$scratch/missing-icon/Fusion.app"
clone_bundle "$valid" "$missing_icon"
/bin/rm "$missing_icon/Contents/Resources/Fusion.icns"
expect_failure "missing bundled icon" "$verifier" --bundle "$missing_icon"

symbolic_icon="$scratch/symbolic-icon/Fusion.app"
clone_bundle "$valid" "$symbolic_icon"
/bin/rm "$symbolic_icon/Contents/Resources/Fusion.icns"
/bin/ln -s /usr/bin/true "$symbolic_icon/Contents/Resources/Fusion.icns"
expect_failure "symbolic bundled icon" "$verifier" --bundle "$symbolic_icon"

empty_icon="$scratch/empty-icon/Fusion.app"
clone_bundle "$valid" "$empty_icon"
: > "$empty_icon/Contents/Resources/Fusion.icns"
expect_failure "empty bundled icon" "$verifier" --bundle "$empty_icon"

corrupt_icon="$scratch/corrupt-icon/Fusion.app"
clone_bundle "$valid" "$corrupt_icon"
printf 'corrupt icns\n' > "$corrupt_icon/Contents/Resources/Fusion.icns"
expect_failure "corrupt bundled icon" "$verifier" --bundle "$corrupt_icon"

background="$scratch/background/Fusion.app"
clone_bundle "$valid" "$background"
/usr/libexec/PlistBuddy -c 'Set :LSBackgroundOnly true' "$background/Contents/Info.plist"
expect_failure "background-only app" "$verifier" --bundle "$background"

agent="$scratch/agent/Fusion.app"
clone_bundle "$valid" "$agent"
/usr/libexec/PlistBuddy -c 'Set :LSUIElement true' "$agent/Contents/Info.plist"
expect_failure "UI-element app" "$verifier" --bundle "$agent"

symbolic="$scratch/symbolic/Fusion.app"
/bin/mkdir -p "$(/usr/bin/dirname "$symbolic")"
/bin/ln -s "$valid" "$symbolic"
expect_failure "symbolic app bundle" "$verifier" --bundle "$symbolic"

sign_bundle_payload "$valid" - >/dev/null
before_manifest="$(directory_manifest "$valid")"
"$verifier" --signed-bundle "$valid" >/dev/null
after_manifest="$(directory_manifest "$valid")"
[[ "$before_manifest" == "$after_manifest" ]] || exit 1
printf 'tamper\n' >>"$valid/Contents/Resources/fusion-native-runtime.cjs"
expect_failure "tampered signed bundle" "$verifier" --signed-bundle "$valid"

if /usr/bin/grep -q 'mdimport' "$verifier"; then
  printf 'The verifier must not use mdimport as a discovery mechanism.\n' >&2
  exit 1
fi
/usr/bin/grep -Fq '/usr/bin/mdls' "$verifier"
/usr/bin/grep -Fq '/usr/bin/mdfind' "$verifier"
/usr/bin/grep -Fq '/usr/bin/open -b' "$verifier"
/usr/bin/grep -Fq -- '--spotlight' "$verifier"

/bin/mkdir -p "$scratch/clang-module-cache"
/usr/bin/xcrun swiftc -module-cache-path "$scratch/clang-module-cache" \
  -typecheck "$app_root/script/verify_foreground_window.swift"
CLANG_MODULE_CACHE_PATH="$scratch/clang-module-cache" \
  /usr/bin/xcrun swift "$app_root/script/verify_foreground_window.swift" --self-test
printf 'Spotlight packaging contract tests passed.\n'
