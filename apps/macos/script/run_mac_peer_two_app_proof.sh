#!/bin/zsh
# Disposable, Debug-only two-process Mac peer proof. The caller builds FusionMac
# and watches both windows. This script never grants or answers a system prompt.
set -euo pipefail

usage() {
  print -u2 'usage: run_mac_peer_two_app_proof.sh start|start-headless ABSOLUTE_DEBUG_FUSIONMAC_BINARY ABSOLUTE_NEW_SCRATCH_ROOT ABSOLUTE_TEST_SB'
  print -u2 '       run_mac_peer_two_app_proof.sh command ABSOLUTE_SCRATCH_ROOT host|join ACTION'
  print -u2 '       run_mac_peer_two_app_proof.sh report ABSOLUTE_SCRATCH_ROOT'
  print -u2 '       run_mac_peer_two_app_proof.sh stop ABSOLUTE_SCRATCH_ROOT'
  exit 64
}

(( $# >= 2 )) || usage
action=$1
case "$action" in
  start|start-headless)
    (( $# == 4 )) || usage
    [[ "$2" == /* && "$3" == /* && "$4" == /* && -x "$2" && ! -e "$3" && -f "$4" ]] || usage
    binary=$(/usr/bin/realpath "$2")
    sandbox=$(/usr/bin/realpath "$4")
    proof_switch=--mac-peer-loopback-proof
    [[ "$action" == start-headless ]] && proof_switch=--mac-peer-loopback-proof-headless
    root=$3
    /bin/mkdir -m 700 "$root"
    root=$(/usr/bin/realpath "$root")
    for side in host join; do
      /bin/mkdir -m 700 "$root/$side-app" "$root/$side-home" "$root/$side-tmp"
      /bin/cp "$binary" "$root/$side-app/FusionMac"
      /usr/bin/cmp -s "$binary" "$root/$side-app/FusionMac"
      /bin/chmod 700 "$root/$side-app/FusionMac"
    done
    /usr/bin/sandbox-exec -f "$sandbox" -D "PROOF_DIR=$root" \
      /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$root/host-home" CFFIXED_USER_HOME="$root/host-home" TMPDIR="$root/host-tmp/" \
      "$root/host-app/FusionMac" "$proof_switch" host "$root" > "$root/host.stdout" 2> "$root/host.stderr" &
    host_pid=$!
    print -r -- "$host_pid" > "$root/host.pid"
    /usr/bin/sandbox-exec -f "$sandbox" -D "PROOF_DIR=$root" \
      /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$root/join-home" CFFIXED_USER_HOME="$root/join-home" TMPDIR="$root/join-tmp/" \
      "$root/join-app/FusionMac" "$proof_switch" join "$root" > "$root/join.stdout" 2> "$root/join.stderr" &
    join_pid=$!
    print -r -- "$join_pid" > "$root/join.pid"
    print -r -- "Scratch root: $root"
    print -r -- "Exact binary SHA-256: $(/usr/bin/shasum -a 256 "$binary" | /usr/bin/awk '{print $1}')"
    print -r -- "Sandbox wrapper PIDs: host $host_pid · join $join_pid"
    print -r -- 'Watch system UI. If any permission, keychain, account, firewall, or network prompt appears, stop both processes without answering it.'
    if [[ "$action" == start ]]; then
      print -r -- 'Click Begin pairing on Cedar, Join pairing on Juniper, compare the words, then click Yes on each Mac separately.'
      print -r -- 'On both Macs turn on Direct Mac connections. Click Ask on one, Allow on the other. Send one test message each way.'
    else
      print -r -- 'Headless controls use one explicit command file per process. Send begin-offer, join-offer, approve-comparison on each side separately, then consent-on on each, ask, and allow.'
    fi
    print -r -- 'Exercise direct socket loss, simulated sleep, new loopback address after fresh consent, and unpair as directed by the focused fault plan.'
    ;;
  command)
    (( $# == 4 )) || usage
    [[ "$2" == /* && -d "$2" && ( "$3" == host || "$3" == join ) ]] || usage
    /usr/bin/python3 - "$2" "$3" "$4" <<'PY'
import json, os, pathlib, stat, sys, tempfile
root, side, action = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
allowed = {'begin-offer', 'join-offer', 'approve-comparison', 'consent-on', 'ask', 'allow',
           'decline', 'direct-off', 'send', 'sleep', 'address-change', 'direct-loss',
           'lose-next-receipt', 'unpair', 'stop'}
if action not in allowed:
    raise SystemExit('unsupported proof action')
info = root.stat()
if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
    raise SystemExit('proof root identity failed')
path = root / f'{side}-command.json'
previous = json.loads(path.read_text())['sequence'] if path.exists() else 0
sequence = previous + 1
with tempfile.NamedTemporaryFile(mode='w', dir=root, prefix=f'.{side}-command-', delete=False) as file:
    json.dump({'sequence': sequence, 'action': action}, file)
    file.flush()
    os.fsync(file.fileno())
    temporary = file.name
os.replace(temporary, path)
print(f'{side} command {sequence}: {action}')
PY
    ;;
  report)
    (( $# == 2 )) || usage
    [[ "$2" == /* && -d "$2" ]] || usage
    /usr/bin/python3 - "$2" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
for side in ('host', 'join'):
    path = root / f'{side}-events.jsonl'
    if not path.is_file():
        print(f'{side}: no journal; proof has not reached transport startup')
        continue
    rows = [json.loads(line) for line in path.read_text().splitlines() if line]
    events = [row['event'] for row in rows]
    last = rows[-1]
    print(f"{side}: events={','.join(events)}")
    print(f"{side}: sent={last['sent']} received={last['received']} direct={last['direct']} "
          f"relay={last['relay']} duplicates={last['duplicates']} fallback={last['fallback']}")
    if last['duplicates']:
        print(f'{side}: {last["duplicates"]} duplicate frames rejected or deduplicated; check accepted dispatch count')
    if 'pair.linked' not in events:
        print(f'{side}: pairing is not yet proven')
    elif 'pair.approved' not in events:
        print(f'{side}: missing explicit comparison approval')
print('Review both windows, captured journals, and focused fault evidence before accepting this proof.')
PY
    ;;
  stop)
    (( $# == 2 )) || usage
    [[ "$2" == /* && -d "$2" ]] || usage
    root=$(/usr/bin/realpath "$2")
    for side in host join; do
      [[ -f "$root/$side.pid" ]] || continue
      pid=$(<"$root/$side.pid")
      [[ "$pid" == <-> ]] || continue
      command=$(/bin/ps -p "$pid" -o command= 2>/dev/null || true)
      [[ "$command" == *"$root/$side-app/FusionMac --mac-peer-loopback-proof"*" $side $root"* ]] || continue
      /bin/kill -TERM "$pid"
      print -r -- "Stopped $side PID $pid"
    done
    ;;
  *) usage ;;
esac
