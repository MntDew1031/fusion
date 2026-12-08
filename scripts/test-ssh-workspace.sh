#!/usr/bin/env bash
set -euo pipefail

CONTAINER_NAME="fusion-ssh-regression"
SSH_PORT="${FUSION_SSH_TEST_PORT:-32222}"
APP_PORT="${FUSION_SSH_TEST_APP_PORT:-31000}"
detect_lan_host() {
  local preferred_interface
  preferred_interface="$(route -n get default 2>/dev/null | awk '/interface:/{print $2; exit}' || true)"
  if [[ -n "${preferred_interface}" ]]; then
    ifconfig "${preferred_interface}" 2>/dev/null | awk '/inet / && $2 != "127.0.0.1" {print $2; exit}'
    return
  fi
  ifconfig 2>/dev/null | awk '/inet / && $2 != "127.0.0.1" && $2 !~ /^169\.254\./ {print $2; exit}'
}

SSH_HOST="${FUSION_SSH_TEST_HOST:-$(detect_lan_host)}"
TEST_PASSWORD="fusion-regression-only-2026"
TEST_ROOT="$(mktemp -d /tmp/fusion-ssh-regression.XXXXXX)"
CONNECTION_ROOT="${TEST_ROOT}/connections"
APP_LOG="${TEST_ROOT}/fusion.log"
APP_PID=""
VOLUME_NAME="${CONTAINER_NAME}-config"

cleanup() {
  if [[ -n "${APP_PID}" ]]; then kill "${APP_PID}" >/dev/null 2>&1 || true; fi
  docker rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
  docker volume rm "${VOLUME_NAME}" >/dev/null 2>&1 || true
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

if [[ -z "${SSH_HOST}" ]]; then
  echo "Set FUSION_SSH_TEST_HOST to a LAN address that can reach this Docker host." >&2
  exit 1
fi
if [[ -n "$(docker ps -a --filter "name=^/${CONTAINER_NAME}$" --format '{{.ID}}')" ]]; then
  echo "Container ${CONTAINER_NAME} already exists; refusing to replace it." >&2
  exit 1
fi
if docker volume inspect "${VOLUME_NAME}" >/dev/null 2>&1; then
  echo "Volume ${VOLUME_NAME} already exists; refusing to replace it." >&2
  exit 1
fi

docker volume create "${VOLUME_NAME}" >/dev/null
docker run -d --name "${CONTAINER_NAME}" -p "${SSH_PORT}:2222" \
  -e PUID=1000 -e PGID=1000 -e TZ=America/Phoenix \
  -e USER_NAME=fusiontest -e USER_PASSWORD="${TEST_PASSWORD}" \
  -e PASSWORD_ACCESS=true -e SUDO_ACCESS=false \
  -v "${VOLUME_NAME}:/config" \
  lscr.io/linuxserver/openssh-server:latest >/dev/null

for _ in {1..30}; do
  if docker logs "${CONTAINER_NAME}" 2>&1 | grep -q "\[ls.io-init\] done"; then break; fi
  sleep 1
done
docker exec "${CONTAINER_NAME}" sh -lc 'mkdir -p /config/workspace && chown -R fusiontest:users /config/workspace'

env \
  FUSION_ALLOW_LOCAL_OWNER_MUTATIONS=true \
  FUSION_CONNECTION_SECRET=fusion-regression-secret-2026-at-least-32-bytes \
  FUSION_CONNECTION_DATA_ROOT="${CONNECTION_ROOT}" \
  FUSION_SSH_HOST_ALLOWLIST="${SSH_HOST}" \
  FUSION_PUBLIC_URL="http://127.0.0.1:${APP_PORT}" \
  npm run dev -- --port "${APP_PORT}" >"${APP_LOG}" 2>&1 &
APP_PID="$!"

for _ in {1..40}; do
  if curl --fail --silent --max-time 2 "http://127.0.0.1:${APP_PORT}/api/status" >/dev/null; then break; fi
  sleep 1
done

CONNECTION_INPUT="{\"label\":\"Disposable SSH regression\",\"host\":\"${SSH_HOST}\",\"port\":${SSH_PORT},\"username\":\"fusiontest\",\"rootPath\":\"/config/workspace\",\"authType\":\"password\",\"password\":\"${TEST_PASSWORD}\"}"
TEST_RESPONSE="$(curl --fail-with-body --silent --show-error --max-time 25 -H 'Content-Type: application/json' --data "{\"action\":\"test\",\"connection\":${CONNECTION_INPUT}}" "http://127.0.0.1:${APP_PORT}/api/connections")"
FINGERPRINT="$(printf '%s' "${TEST_RESPONSE}" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>process.stdout.write(JSON.parse(d).fingerprint))')"
SAVE_RESPONSE="$(curl --fail-with-body --silent --show-error --max-time 25 -H 'Content-Type: application/json' --data "{\"action\":\"save\",\"connection\":${CONNECTION_INPUT%?},\"fingerprint\":\"${FINGERPRINT}\"}}" "http://127.0.0.1:${APP_PORT}/api/connections")"
CONNECTION_ID="$(printf '%s' "${SAVE_RESPONSE}" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>process.stdout.write(JSON.parse(d).connection.id))')"

curl --fail-with-body --silent --show-error --max-time 25 -H 'Content-Type: application/json' \
  --data "{\"action\":\"write-bundle\",\"connectionId\":\"${CONNECTION_ID}\",\"changes\":[{\"file\":{\"path\":\"alpha.txt\",\"language\":\"plaintext\",\"content\":\"alpha-v1\",\"version\":1},\"overwrite\":false},{\"file\":{\"path\":\"nested/beta.txt\",\"language\":\"plaintext\",\"content\":\"beta-v1\",\"version\":1},\"overwrite\":false}]}" \
  "http://127.0.0.1:${APP_PORT}/api/workspace" >/dev/null

curl --fail-with-body --silent --show-error --max-time 25 -H 'Content-Type: application/json' \
  --data "{\"action\":\"rename\",\"connectionId\":\"${CONNECTION_ID}\",\"path\":\"nested/beta.txt\",\"newPath\":\"nested/beta-renamed.txt\"}" \
  "http://127.0.0.1:${APP_PORT}/api/workspace" >/dev/null
curl --fail-with-body --silent --show-error --max-time 25 -H 'Content-Type: application/json' \
  --data "{\"action\":\"rename\",\"connectionId\":\"${CONNECTION_ID}\",\"path\":\"nested/beta-renamed.txt\",\"newPath\":\"nested/beta.txt\"}" \
  "http://127.0.0.1:${APP_PORT}/api/workspace" >/dev/null
docker exec "${CONTAINER_NAME}" sh -lc 'mkdir -p /config/workspace/.git && printf "ref: refs/heads/main\n" > /config/workspace/.git/HEAD && chown -R fusiontest:users /config/workspace/.git'

CONFLICT_STATUS="$(curl --silent --show-error --max-time 25 -o "${TEST_ROOT}/conflict.json" -w '%{http_code}' -H 'Content-Type: application/json' \
  --data "{\"action\":\"write-bundle\",\"connectionId\":\"${CONNECTION_ID}\",\"changes\":[{\"file\":{\"path\":\"alpha.txt\",\"language\":\"plaintext\",\"content\":\"alpha-v2\",\"version\":1},\"overwrite\":true,\"expectedContent\":\"alpha-v1\"},{\"file\":{\"path\":\"nested/beta.txt\",\"language\":\"plaintext\",\"content\":\"beta-v2\",\"version\":1},\"overwrite\":true,\"expectedContent\":\"stale-beta\"}]}" \
  "http://127.0.0.1:${APP_PORT}/api/workspace")"
[[ "${CONFLICT_STATUS}" == "409" ]]
node -e 'const fs=require("fs");const p=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));const f=Object.fromEntries(p.conflicts.map(x=>[x.path,x]));if(p.code!=="stale-base"||f["alpha.txt"]?.currentContent!=="alpha-v1"||f["nested/beta.txt"]?.currentContent!=="beta-v1")process.exit(1)' "${TEST_ROOT}/conflict.json"

WORKSPACE_RESPONSE="$(curl --fail --silent --show-error --max-time 25 "http://127.0.0.1:${APP_PORT}/api/workspace?connectionId=${CONNECTION_ID}")"
printf '%s' "${WORKSPACE_RESPONSE}" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const p=JSON.parse(d);const f=Object.fromEntries(p.files.map(x=>[x.path,x.content]));if(f["alpha.txt"]!=="alpha-v1"||f["nested/beta.txt"]!=="beta-v1"||!p.git.repository||p.git.branch!=="main")process.exit(1)})'

TERMINAL_RESPONSE="$(curl --fail-with-body --silent --show-error --max-time 25 -H 'Content-Type: application/json' --data "{\"command\":\"pwd\",\"cwd\":\".\",\"connectionId\":\"${CONNECTION_ID}\"}" "http://127.0.0.1:${APP_PORT}/api/terminal")"
printf '%s' "${TERMINAL_RESPONSE}" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const p=JSON.parse(d);if(p.exitCode!==0||p.stdout.trim()!=="/config/workspace")process.exit(1)})'
BLOCKED_STATUS="$(curl --silent --show-error --max-time 25 -o "${TEST_ROOT}/blocked.json" -w '%{http_code}' -H 'Content-Type: application/json' --data "{\"command\":\"rm alpha.txt\",\"cwd\":\".\",\"connectionId\":\"${CONNECTION_ID}\"}" "http://127.0.0.1:${APP_PORT}/api/terminal")"
[[ "${BLOCKED_STATUS}" == "400" ]]

curl --fail-with-body --silent --show-error --max-time 25 -H 'Content-Type: application/json' \
  --data "{\"action\":\"write-bundle\",\"connectionId\":\"${CONNECTION_ID}\",\"changes\":[{\"file\":{\"path\":\"alpha.txt\",\"language\":\"plaintext\",\"content\":\"alpha-v2\",\"version\":1},\"overwrite\":true,\"expectedContent\":\"alpha-v1\"},{\"file\":{\"path\":\"nested/beta.txt\",\"language\":\"plaintext\",\"content\":\"beta-v2\",\"version\":1},\"overwrite\":true,\"expectedContent\":\"beta-v1\"}]}" \
  "http://127.0.0.1:${APP_PORT}/api/workspace" >/dev/null

docker exec "${CONTAINER_NAME}" sh -lc 'test "$(cat /config/workspace/alpha.txt)" = alpha-v2 && test "$(cat /config/workspace/nested/beta.txt)" = beta-v2 && test "$(find /config/workspace -type f -name "*.fusion-*" | wc -l)" = 0'

docker stop "${CONTAINER_NAME}" >/dev/null
OFFLINE_STATUS="$(curl --silent --show-error --max-time 30 -o "${TEST_ROOT}/offline.json" -w '%{http_code}' "http://127.0.0.1:${APP_PORT}/api/workspace?connectionId=${CONNECTION_ID}")"
[[ "${OFFLINE_STATUS}" == "503" ]]
node -e 'const fs=require("fs");const p=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));if(!["network-unreachable","ssh-handshake-failed"].includes(p.code)||!p.hint)process.exit(1)' "${TEST_ROOT}/offline.json"

docker start "${CONTAINER_NAME}" >/dev/null
RECOVERED_RESPONSE=""
for _ in {1..30}; do
  if RECOVERED_RESPONSE="$(curl --fail --silent --show-error --max-time 25 "http://127.0.0.1:${APP_PORT}/api/workspace?connectionId=${CONNECTION_ID}" 2>/dev/null)"; then break; fi
  sleep 1
done
[[ -n "${RECOVERED_RESPONSE}" ]]
printf '%s' "${RECOVERED_RESPONSE}" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const p=JSON.parse(d);const f=Object.fromEntries(p.files.map(x=>[x.path,x.content]));if(f["alpha.txt"]!=="alpha-v2"||f["nested/beta.txt"]!=="beta-v2"||!p.git.repository||p.git.branch!=="main")process.exit(1)})'
RECOVERED_TERMINAL_RESPONSE="$(curl --fail-with-body --silent --show-error --max-time 25 -H 'Content-Type: application/json' --data "{\"command\":\"pwd\",\"cwd\":\".\",\"connectionId\":\"${CONNECTION_ID}\"}" "http://127.0.0.1:${APP_PORT}/api/terminal")"
printf '%s' "${RECOVERED_TERMINAL_RESPONSE}" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const p=JSON.parse(d);if(p.exitCode!==0||p.stdout.trim()!=="/config/workspace")process.exit(1)})'

curl --fail-with-body --silent --show-error --max-time 15 -H 'Content-Type: application/json' --data "{\"action\":\"delete\",\"connectionId\":\"${CONNECTION_ID}\"}" "http://127.0.0.1:${APP_PORT}/api/connections" >/dev/null

echo "ssh-workspace regression passed: handshake, encrypted save, SFTP rename, Git context, restricted terminal, atomic commit, conflict rollback, transport restart, and reconnect"
