#!/usr/bin/env bash
set -euo pipefail

# End-to-end regression for the mounted (deployment storage) workspace.
#
# The device contract mocks /api/workspace, which proves the UI contract but not
# that bytes reach the disk. This drives the real API against a real directory
# and asserts on the filesystem afterwards, so a path-containment or
# atomic-write regression cannot pass.

APP_PORT="${FUSION_MOUNTED_TEST_APP_PORT:-31010}"
TEST_ROOT="$(mktemp -d /tmp/fusion-mounted-regression.XXXXXX)"
WORKSPACE_ROOT="${TEST_ROOT}/workspace"
APP_LOG="${TEST_ROOT}/fusion.log"
APP_PID=""

cleanup() {
  if [[ -n "${APP_PID}" ]]; then kill "${APP_PID}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

mkdir -p "${WORKSPACE_ROOT}/nested"
printf 'alpha-v1' > "${WORKSPACE_ROOT}/alpha.txt"
printf 'beta-v1' > "${WORKSPACE_ROOT}/nested/beta.txt"
# A real repository marker so Git detection is exercised rather than mocked.
mkdir -p "${WORKSPACE_ROOT}/.git"
printf 'ref: refs/heads/main\n' > "${WORKSPACE_ROOT}/.git/HEAD"

FUSION_ALLOW_LOCAL_OWNER_MUTATIONS=true \
  FUSION_WORKSPACE_ROOT="${WORKSPACE_ROOT}" \
  FUSION_WORKSPACE_LABEL="Mounted regression" \
  FUSION_CONNECTION_SECRET=fusion-regression-secret-2026-at-least-32-bytes \
  FUSION_PUBLIC_URL="http://127.0.0.1:${APP_PORT}" \
  npm run dev -- --port "${APP_PORT}" >"${APP_LOG}" 2>&1 &
APP_PID="$!"

for _ in {1..40}; do
  if curl --fail --silent --max-time 2 "http://127.0.0.1:${APP_PORT}/api/status" >/dev/null; then break; fi
  sleep 1
done

api() { curl --fail-with-body --silent --show-error --max-time 25 -H 'Content-Type: application/json' "$@"; }

# The mounted workspace reports its real contents and detects the repository.
WORKSPACE_RESPONSE="$(curl --fail --silent --show-error --max-time 25 "http://127.0.0.1:${APP_PORT}/api/workspace?connectionId=mounted")"
printf '%s' "${WORKSPACE_RESPONSE}" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const p=JSON.parse(d);const f=Object.fromEntries(p.files.map(x=>[x.path,x.content]));if(!p.enabled)throw new Error("mounted workspace disabled");if(f["alpha.txt"]!=="alpha-v1")throw new Error("alpha.txt not read from disk");if(f["nested/beta.txt"]!=="beta-v1")throw new Error("nested file not read from disk");if(!p.git?.repository||p.git.branch!=="main")throw new Error("git not detected")})'

# The operator-configured label must win over the directory basename, and the
# workspace and Memory surfaces must agree — they previously disagreed, showing
# one mount under two different names.
printf '%s' "${WORKSPACE_RESPONSE}" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const p=JSON.parse(d);if(p.label!=="Mounted regression")throw new Error(`FUSION_WORKSPACE_LABEL ignored; got ${p.label}`)})'
MEMORY_RESPONSE="$(curl --fail --silent --show-error --max-time 25 "http://127.0.0.1:${APP_PORT}/api/memory-vault?workspaceKey=browser-browser")"
printf '%s' "${MEMORY_RESPONSE}" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const p=JSON.parse(d);const m=(p.workspaces||[]).find(w=>w.key==="server-mounted");if(!m)throw new Error("mounted workspace missing from Memory catalog");if(m.label!=="Mounted regression")throw new Error(`Memory label disagrees with workspace label: ${m.label}`)})'

# A bundle write must land on disk exactly.
api --data '{"action":"write-bundle","connectionId":"mounted","changes":[{"file":{"path":"gamma.txt","language":"plaintext","content":"gamma-v1","version":1},"overwrite":false},{"file":{"path":"nested/delta.txt","language":"plaintext","content":"delta-v1","version":1},"overwrite":false}]}' \
  "http://127.0.0.1:${APP_PORT}/api/workspace" >/dev/null
[[ "$(cat "${WORKSPACE_ROOT}/gamma.txt")" == "gamma-v1" ]]
[[ "$(cat "${WORKSPACE_ROOT}/nested/delta.txt")" == "delta-v1" ]]

# The browser importer accepts up to 80 files. The API and atomic filesystem
# writer must honor that same contract so a large explicit upload cannot fail
# after the preview has already accepted it.
BULK_PAYLOAD="$(node -e 'const changes=Array.from({length:80},(_,index)=>({file:{path:`bulk/file-${String(index).padStart(2,"0")}.txt`,language:"plaintext",content:`bulk-${index}`,version:1},overwrite:false}));process.stdout.write(JSON.stringify({action:"write-bundle",connectionId:"mounted",changes}))')"
api --data "${BULK_PAYLOAD}" "http://127.0.0.1:${APP_PORT}/api/workspace" >/dev/null
[[ "$(find "${WORKSPACE_ROOT}/bulk" -type f | wc -l | tr -d ' ')" == "80" ]]

# A stale base must be refused as a whole, leaving the disk untouched. Writing
# one file and rejecting the other would be worse than rejecting both.
CONFLICT_STATUS="$(curl --silent --show-error --max-time 25 -o "${TEST_ROOT}/conflict.json" -w '%{http_code}' -H 'Content-Type: application/json' \
  --data '{"action":"write-bundle","connectionId":"mounted","changes":[{"file":{"path":"alpha.txt","language":"plaintext","content":"alpha-v2","version":1},"overwrite":true,"expectedContent":"alpha-v1"},{"file":{"path":"nested/beta.txt","language":"plaintext","content":"beta-v2","version":1},"overwrite":true,"expectedContent":"stale-beta"}]}' \
  "http://127.0.0.1:${APP_PORT}/api/workspace")"
[[ "${CONFLICT_STATUS}" == "409" ]]
[[ "$(cat "${WORKSPACE_ROOT}/alpha.txt")" == "alpha-v1" ]]
node -e 'const p=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));if(p.code!=="stale-base")throw new Error("expected stale-base code");const f=Object.fromEntries(p.conflicts.map(x=>[x.path,x]));if(f["nested/beta.txt"]?.currentContent!=="beta-v1")throw new Error(`conflict must carry the current content: ${JSON.stringify(p)}`)' "${TEST_ROOT}/conflict.json"

# A revalidated retry commits both files atomically.
api --data '{"action":"write-bundle","connectionId":"mounted","changes":[{"file":{"path":"alpha.txt","language":"plaintext","content":"alpha-v2","version":1},"overwrite":true,"expectedContent":"alpha-v1"},{"file":{"path":"nested/beta.txt","language":"plaintext","content":"beta-v2","version":1},"overwrite":true,"expectedContent":"beta-v1"}]}' \
  "http://127.0.0.1:${APP_PORT}/api/workspace" >/dev/null
[[ "$(cat "${WORKSPACE_ROOT}/alpha.txt")" == "alpha-v2" ]]
[[ "$(cat "${WORKSPACE_ROOT}/nested/beta.txt")" == "beta-v2" ]]
# Atomic writes use temporary files; none may survive a successful commit.
[[ "$(find "${WORKSPACE_ROOT}" -type f -name '*.fusion-*' | wc -l | tr -d ' ')" == "0" ]]

# Path containment: traversal must be refused and must not write outside root.
for ESCAPE in '../escaped.txt' 'nested/../../escaped.txt' '/etc/escaped.txt'; do
  STATUS="$(curl --silent --show-error --max-time 25 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
    --data "{\"action\":\"write-bundle\",\"connectionId\":\"mounted\",\"changes\":[{\"file\":{\"path\":\"${ESCAPE}\",\"language\":\"plaintext\",\"content\":\"escaped\",\"version\":1},\"overwrite\":true}]}" \
    "http://127.0.0.1:${APP_PORT}/api/workspace")"
  if [[ "${STATUS}" == "200" ]]; then echo "traversal '${ESCAPE}' was accepted" >&2; exit 1; fi
done
[[ ! -f "${TEST_ROOT}/escaped.txt" ]]

# Rename round-trips through the real filesystem.
api --data '{"action":"rename","connectionId":"mounted","path":"gamma.txt","newPath":"nested/gamma.txt"}' "http://127.0.0.1:${APP_PORT}/api/workspace" >/dev/null
[[ -f "${WORKSPACE_ROOT}/nested/gamma.txt" && ! -f "${WORKSPACE_ROOT}/gamma.txt" ]]

echo "mounted-workspace regression passed: real reads, operator label, Git detection, 80-file atomic import, stale-base rollback, traversal containment, and rename"
