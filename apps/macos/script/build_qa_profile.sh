#!/bin/bash
set -euo pipefail
umask 077

app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
repository_root="$(cd "$app_root/../.." && pwd -P)"
packaging_common="$app_root/script/packaging_common.sh"
# shellcheck source=packaging_common.sh
source "$packaging_common"
freeze_packaging_contract

usage() {
  cat <<'EOF'
Usage: build_qa_profile.sh --endpoint <canonical-private-http(s)-base/v1> [--ad-hoc | --hardened-runtime]
                           [--bundled-node]
                           [--chat-sync-loopback-manifest PATH]
                           [--render328] [--chatstore-69e] [--ssh-reconnect-port PORT]
                           [--visual-preview | --offline-workflow | --chatgpt-catalog | --fake-model | --custom-catalog | --device-link]
                           [--linked-macs]

Builds a separately identified Fusion Chat QA bundle and retained private data
root. The script does not install or launch the bundle. Stable configured
signing is used by default; --ad-hoc selects ad-hoc QA signing.
--hardened-runtime uses the release signing flags with the isolated QA identity
and browser media entitlements.
--bundled-node requires --hardened-runtime and stages the same pinned Node as release.

With --offline-workflow, a compile-only deterministic generator replaces provider
inference. It uses private storage and disabled credential/account adapters, but
is NOT a whole-app sandbox. Native edit/command review and command sandboxing
remain unchanged. Launch requires the separately reviewed isolation handoff.
Its inert endpoint must be http://127.0.0.1:1/v1. No server is used.

With --chatgpt-catalog, only the ChatGPT sign-in and catalog settings are exposed.
The signed private candidate has its own account root and Keychain namespace;
text/workspace requests are disabled. It requires configured signing and the
inert endpoint http://127.0.0.1:1/v1, and cannot combine with other QA modes.
Building does not authorize browser consent, Keychain access or launch.

With --fake-model, the ordinary private QA bundle pins a synthetic model ID
and requires an explicit 127.0.0.1 HTTP fixture port. It uses no model key.
Add --render328 with --endpoint http://127.0.0.1:1/v1 to use the nine in-process
rendering scripts without a server.
Add --chatstore-69e with --endpoint http://127.0.0.1:1/v1 for four named,
in-process provider shapes using the private folder chat store and native tools.
The private project and browser fixtures need no server. Directly launched QA
children can pause on a fixture prompt with FUSION_CHATSTORE_QA_CUT=append or tool.
Add --ssh-reconnect-port with --chatstore-69e to allow key-file SSH to the signed
127.0.0.1 fixture port, with host enrollments and sessions in this QA profile.

With --custom-catalog, the private QA bundle uses the production Custom model
chooser with one synthetic connection pinned to an explicit 127.0.0.1 HTTP
fixture port. Its signed sandbox limits network access to that port.

With --device-link, the hardened QA bundle uses the native Linked phones
interface with the 3411 loopback sign-in fixture and its isolated Keychain
service. The deterministic engine runs in process. The bundled JavaScript
helper exits immediately if launched. The model endpoint must be http://127.0.0.1:1/v1.
Use launch_device_link_qa.sh with the printed QA app path and shared fixture UUID.
It keeps the private QA home and lets macOS create app-scoped project bookmarks.
Open the printed synthetic project and allow it in Account → Linked phones.

With --linked-macs, the Debug QA bundle declares the Bonjour services used for
first pairing and saved pairs. Use its --mac-peer-first-pair entry point to test
pairing. The local-network permission is exercised only in the separate run.
EOF
}

endpoint=""
signing_mode="configured"
hardened_runtime="false"
bundled_node="false"
visual_preview="false"
offline_workflow="false"
chatgpt_catalog="false"
fake_model="false"
render328="false"
chatstore_69e="false"
ssh_reconnect_port=""
custom_catalog="false"
device_link="false"
linked_macs="false"
chat_sync_manifest=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --endpoint)
      [[ $# -ge 2 && -z "$endpoint" ]] || packaging_fail "--endpoint requires one value and may appear only once"
      endpoint="$2"
      shift 2
      ;;
    --ad-hoc)
      [[ "$signing_mode" == "configured" ]] || packaging_fail "--ad-hoc may appear only once"
      signing_mode="ad-hoc"
      shift
      ;;
    --hardened-runtime)
      [[ "$hardened_runtime" == "false" ]] || packaging_fail "--hardened-runtime may appear only once"
      hardened_runtime="true"
      shift
      ;;
    --bundled-node)
      [[ "$bundled_node" == "false" ]] || packaging_fail "--bundled-node may appear only once"
      bundled_node="true"
      shift
      ;;
    --visual-preview)
      [[ "$visual_preview" == "false" ]] || packaging_fail "--visual-preview may appear only once"
      visual_preview="true"
      shift
      ;;
    --offline-workflow)
      [[ "$offline_workflow" == "false" ]] || packaging_fail "--offline-workflow may appear only once"
      offline_workflow="true"
      shift
      ;;
    --chatgpt-catalog)
      [[ "$chatgpt_catalog" == "false" ]] || packaging_fail "--chatgpt-catalog may appear only once"
      chatgpt_catalog="true"
      shift
      ;;
    --render328)
      [[ "$render328" == "false" ]] || packaging_fail "--render328 may appear only once"
      render328="true"
      shift
      ;;
    --chatstore-69e)
      [[ "$chatstore_69e" == "false" ]] || packaging_fail "--chatstore-69e may appear only once"
      chatstore_69e="true"
      shift
      ;;
    --ssh-reconnect-port)
      [[ $# -ge 2 && -z "$ssh_reconnect_port" && "$2" =~ ^[1-9][0-9]{3,4}$ ]] || +        packaging_fail "--ssh-reconnect-port requires one decimal port"
      [[ "$2" -ge 1024 && "$2" -le 65535 ]] || packaging_fail "SSH fixture port is out of range"
      ssh_reconnect_port="$2"
      shift 2
      ;;
    --fake-model)
      [[ "$fake_model" == "false" ]] || packaging_fail "--fake-model may appear only once"
      fake_model="true"
      shift
      ;;
    --chat-sync-loopback-manifest)
      [[ $# -ge 2 && -z "$chat_sync_manifest" && -f "$2" && ! -L "$2" ]] || packaging_fail "chat sync requires one regular fixture manifest"
      chat_sync_manifest="$2"
      shift 2
      ;;
    --custom-catalog)
      [[ "$custom_catalog" == "false" ]] || packaging_fail "--custom-catalog may appear only once"
      custom_catalog="true"
      shift
      ;;
    --device-link)
      [[ "$device_link" == "false" ]] || packaging_fail "--device-link may appear only once"
      device_link="true"
      shift
      ;;
    --linked-macs)
      [[ "$linked_macs" == "false" ]] || packaging_fail "--linked-macs may appear only once"
      linked_macs="true"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      packaging_fail "unknown QA packaging argument: $1"
      ;;
  esac
done
[[ -n "$endpoint" ]] || { usage >&2; packaging_fail "--endpoint is required"; }
[[ "$hardened_runtime" == "false" || "$signing_mode" == "configured" ]] || \
  packaging_fail "--hardened-runtime requires Developer ID signing"
[[ "$bundled_node" == "false" || "$hardened_runtime" == "true" ]] || \
  packaging_fail "--bundled-node requires --hardened-runtime"
[[ "$offline_workflow" == "false" || ( "$visual_preview" == "false" && "$endpoint" == "http://127.0.0.1:1/v1" ) ]] || \
  packaging_fail "offline workflow requires its inert endpoint and cannot use visual preview"
[[ "$chatgpt_catalog" == "false" || ( "$visual_preview" == "false" && \
   "$offline_workflow" == "false" && "$fake_model" == "false" && "$custom_catalog" == "false" && "$signing_mode" == "configured" && \
   "$endpoint" == "http://127.0.0.1:1/v1" ) ]] || \
  packaging_fail "ChatGPT catalog QA requires configured signing, its inert endpoint, and no other QA mode"
[[ "$fake_model" == "false" || ( "$visual_preview" == "false" && \
   "$offline_workflow" == "false" && "$chatgpt_catalog" == "false" && "$custom_catalog" == "false" && \
   "$endpoint" =~ ^http://127\.0\.0\.1:[1-9][0-9]*/v1$ ) ]] || \
  packaging_fail "Fake model QA requires an explicit 127.0.0.1 HTTP fixture port and ordinary private QA mode"
[[ "$render328" == "false" || ( "$fake_model" == "true" && "$endpoint" == "http://127.0.0.1:1/v1" ) ]] || \
  packaging_fail "Render328 requires --fake-model and its inert endpoint"
[[ "$chatstore_69e" == "false" || ( "$fake_model" == "true" && "$render328" == "false" && \
   "$endpoint" == "http://127.0.0.1:1/v1" && "$signing_mode" == "configured" ) ]] || \
  packaging_fail "Chatstore69E requires --fake-model, configured signing, its inert endpoint, and no render profile"
[[ -z "$ssh_reconnect_port" || "$chatstore_69e" == "true" ]] || \
  packaging_fail "SSH reconnect QA requires --chatstore-69e"
[[ "$custom_catalog" == "false" || ( "$visual_preview" == "false" && \
   "$offline_workflow" == "false" && "$chatgpt_catalog" == "false" && "$fake_model" == "false" && \
   "$endpoint" =~ ^http://127\.0\.0\.1:[1-9][0-9]*/v1$ ) ]] || \
  packaging_fail "Custom catalog QA requires an explicit 127.0.0.1 HTTP fixture port and no other QA mode"

[[ "$device_link" == "false" || ( "$hardened_runtime" == "true" && \
   "$endpoint" == "http://127.0.0.1:1/v1" && "$visual_preview" == "false" && \
   "$offline_workflow" == "false" && "$chatgpt_catalog" == "false" && "$fake_model" == "false" && \
   "$custom_catalog" == "false" && -z "$chat_sync_manifest" ) ]] || \
  packaging_fail "Device-link QA requires hardened Developer ID signing, the inert model endpoint, and its own QA mode"

[[ "$linked_macs" == "false" || ( "$device_link" == "false" && "$chatgpt_catalog" == "false" &&
   "$custom_catalog" == "false" && "$visual_preview" == "false" && "$offline_workflow" == "false" ) ]] ||
  packaging_fail "Linked Macs QA requires the ordinary QA entry point"

if [[ -n "$chat_sync_manifest" ]]; then
  [[ "$fake_model" == "true" && "$endpoint" == "http://127.0.0.1:1/v1" && "$render328" == "false" && "$chatstore_69e" == "false" ]] || packaging_fail "Chat sync fixture requires ordinary fake-model QA with its inert endpoint"
  /usr/bin/python3 - "$chat_sync_manifest" <<'PYCHAT'
import base64, json, os, pathlib, stat, sys
from urllib.parse import urlsplit
p = pathlib.Path(sys.argv[1])
resolved = p.resolve()
if p.is_symlink() or resolved.is_relative_to(pathlib.Path.home() / "Library") or resolved.is_relative_to(pathlib.Path.home() / ".codex") or ".fusion-data" in resolved.parts:
    raise SystemExit("Chat sync manifest cannot come from an installed or real profile")
s = p.lstat()
if not stat.S_ISREG(s.st_mode) or s.st_uid != os.getuid() or s.st_size > 16384 or not p.parent.name.startswith("M114B-LOOPBACK-"):
    raise SystemExit("Chat sync manifest must belong to a disposable M114B-LOOPBACK fixture directory")
v = json.loads(p.read_text())
u = urlsplit(v["issuer"])
if set(v) != {"issuer", "certificateDER"} or u.scheme != "https" or u.hostname != "127.0.0.1" or not u.port or not 1024 <= u.port <= 65535 or v["issuer"] != f"https://127.0.0.1:{u.port}":
    raise SystemExit("Chat sync fixture issuer must be a canonical pinned loopback origin")
if not 256 <= len(base64.b64decode(v["certificateDER"], validate=True)) <= 8192:
    raise SystemExit("Invalid fixture certificate size")
PYCHAT
fi

# Match the production custom-provider endpoint contract closely enough that a
# package rejected here never depends on launch-time normalization. This is
# validation only; it performs no discovery or other network request.
/usr/bin/python3 - "$endpoint" <<'PY'
import ipaddress
import re
import sys
from urllib.parse import urlsplit

value = sys.argv[1]
if not (1 <= len(value.encode("utf-8")) <= 500):
    raise SystemExit("QA endpoint must be 1-500 UTF-8 bytes")
if any(ord(character) < 32 or ord(character) == 127 for character in value):
    raise SystemExit("QA endpoint contains a control character")
if any(character in value for character in ("%", "\\", "?", "#")):
    raise SystemExit("QA endpoint contains a disallowed URL component")
try:
    parsed = urlsplit(value)
    port = parsed.port
except ValueError as error:
    raise SystemExit("QA endpoint has an invalid authority") from error
if parsed.scheme not in ("http", "https") or not parsed.hostname:
    raise SystemExit("QA endpoint must use canonical lowercase HTTP or HTTPS")
if parsed.username is not None or parsed.password is not None or parsed.query or parsed.fragment:
    raise SystemExit("QA endpoint must not contain credentials, a query, or a fragment")
if port is not None and not 1 <= port <= 65535:
    raise SystemExit("QA endpoint port is outside 1-65535")
if (parsed.scheme == "http" and port == 80) or (parsed.scheme == "https" and port == 443):
    raise SystemExit("QA endpoint must omit its scheme's default port")
if not parsed.path.endswith("/v1") or parsed.path.endswith("/v1/") or "//" in parsed.path:
    raise SystemExit("QA endpoint path must end in /v1 without a trailing slash")
if not re.fullmatch(r"/[A-Za-z0-9._~/-]*", parsed.path):
    raise SystemExit("QA endpoint path is not canonical")
if any(part in (".", "..") for part in parsed.path.split("/") if part):
    raise SystemExit("QA endpoint path contains dot traversal")

host = parsed.hostname
try:
    address = ipaddress.ip_address(host)
except ValueError:
    lowered = host.lower()
    labels = lowered.split(".")
    if not (lowered == "localhost" or lowered.endswith(".localhost")):
        raise SystemExit("QA endpoint host must be localhost or a numeric private address")
    if (host != lowered or len(lowered.encode("utf-8")) > 253
            or any(not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label) for label in labels)):
        raise SystemExit("QA localhost name is not canonical")
    canonical_host = lowered
else:
    if address.version == 4:
        octets = [int(part) for part in str(address).split(".")]
        first, second = octets[0], octets[1]
        admitted = (first == 10 or first == 127
                    or (first == 100 and 64 <= second <= 127)
                    or (first == 169 and second == 254)
                    or (first == 172 and 16 <= second <= 31)
                    or (first == 192 and second == 168))
        canonical_host = str(address)
    else:
        admitted = (address == ipaddress.IPv6Address("::1")
                    or address in ipaddress.IPv6Network("fc00::/7")
                    or address in ipaddress.IPv6Network("fe80::/10"))
        canonical_host = f"[{address.compressed}]"
    if not admitted:
        raise SystemExit("QA endpoint address is not private or local")

authority = canonical_host + (f":{port}" if port is not None else "")
canonical = f"{parsed.scheme}://{authority}{parsed.path}"
if value != canonical:
    raise SystemExit(f"QA endpoint is not canonical; expected {canonical}")
PY

output_base="/private/tmp/fusion-qa-profiles.noindex"
if [[ "${FUSION_QA_WORKTREE_HOME:-}" == "1" ]]; then
  output_base="$app_root/.build/fusion-qa-profiles.noindex"
fi
scratch="$app_root/.build/qa-profile"
for directory in "$app_root/.build" "$scratch" "$output_base"; do
  if [[ ! -e "$directory" && ! -L "$directory" ]]; then
    ensure_real_directory "$directory"
  else
    assert_real_directory_chain "$directory"
  fi
done

current_uid="$(/usr/bin/id -u)"
for directory in "$output_base"; do
  [[ "$(/usr/bin/stat -f '%u' "$directory")" == "$current_uid" && \
     "$(/usr/bin/stat -f '%Lp' "$directory")" == "700" ]] || \
    packaging_fail "QA output directory must be owned by the current user with mode 0700: $directory"
done

candidate_id="$(/usr/bin/uuidgen)"
[[ "$candidate_id" =~ ^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$ ]] || \
  packaging_fail "uuidgen returned an unexpected QA candidate identifier"
candidate_id_lower="$(printf '%s' "$candidate_id" | /usr/bin/tr '[:upper:]' '[:lower:]')"
candidate_leaf="FusionQAProfile-$candidate_id"
candidate_root="$output_base/$candidate_leaf"
data_root="$candidate_root/data"
bundle_name="Fusion Chat QA.app"
bundle="$candidate_root/$bundle_name"
bundle_id="com.obsidian-raven.fusion.mac.qa.$candidate_id_lower"

assert_exact_child_path "$output_base" "$candidate_root" "$candidate_leaf"
assert_new_path "$candidate_root"
/bin/mkdir -m 700 "$candidate_root"
assert_real_directory_chain "$candidate_root"
/bin/mkdir -m 700 "$data_root"
assert_real_directory_chain "$data_root"
candidate_root="$(cd "$candidate_root" && pwd -P)"
data_root="$(cd "$data_root" && pwd -P)"
[[ "$(/usr/bin/stat -f '%u' "$candidate_root")" == "$current_uid" && \
   "$(/usr/bin/stat -f '%Lp' "$candidate_root")" == "700" && \
   "$(/usr/bin/stat -f '%u' "$data_root")" == "$current_uid" && \
   "$(/usr/bin/stat -f '%Lp' "$data_root")" == "700" ]] || \
  packaging_fail "minted QA directories must be owned by the current user with mode 0700"

printf 'Minted QA candidate root: %s\n' "$candidate_root"
printf 'Retained QA data root: %s\n' "$data_root"
if [[ "$device_link" == "true" ]]; then
  device_link_project="$candidate_root/XD1R Synthetic Project"
  /bin/mkdir -m 700 "$device_link_project"
  printf '# Device-link synthetic project\n' > "$device_link_project/README.md"
  printf 'Device-link synthetic project: %s\n' "$device_link_project"
fi
if [[ "$chatstore_69e" == "true" ]]; then
  /bin/mkdir -m 700 "$data_root/qa69e-project"
  printf 'QA69E synthetic native project read\n' > "$data_root/qa69e-project/qa69e-tool.txt"
fi

offline_profile='(version 1) (allow default) (deny network*)'
run_offline() {
  /usr/bin/sandbox-exec -p "$offline_profile" "$@"
}

runtime_source="$app_root/Runtime/dist/fusion-native-runtime.cjs"
if [[ "$device_link" == "true" ]]; then
  runtime_source="$candidate_root/device-link-disabled-runtime.cjs"
elif [[ "$offline_workflow" == "true" ]]; then
  runtime_source="$candidate_root/offline-runtime.cjs"
fi
swiftterm_source="$app_root/TerminalSpike/renderer/.build-deps/SwiftTerm"
runtime_parent="$(/usr/bin/dirname "$runtime_source")"
assert_real_directory_chain "$runtime_parent"
if [[ -e "$runtime_source" || -L "$runtime_source" ]]; then
  [[ -f "$runtime_source" && ! -L "$runtime_source" ]] || \
    packaging_fail "native runtime output must be a regular non-symbolic file before rebuilding"
else
  assert_new_path "$runtime_source"
fi
[[ -d "$swiftterm_source/.git" && ! -L "$swiftterm_source" && ! -L "$swiftterm_source/.git" ]] || \
  packaging_fail "the reviewed SwiftTerm source must already exist; QA packaging never downloads it"
run_offline /usr/bin/python3 "$app_root/TerminalSpike/renderer/prepare.py" --verify-existing
if [[ "$device_link" == "true" ]]; then
  # The native fixture owns all run execution; an accidental JS launch must fail.
  assert_new_path "$runtime_source"
  (set -o noclobber; printf '%s\n' 'process.exit(78);' > "$runtime_source")
elif [[ "$offline_workflow" == "true" ]]; then
  assert_new_path "$runtime_source"
  run_offline /usr/bin/env npm --prefix "$repository_root" run build:native-runtime -- --qa-offline-output "$runtime_source"
else
  run_offline /usr/bin/env npm --prefix "$repository_root" run build:native-runtime
fi
[[ -f "$runtime_source" && ! -L "$runtime_source" && -s "$runtime_source" ]] || \
  packaging_fail "native runtime build did not produce a regular nonempty helper file"

# SwiftPM normally applies its own manifest/build sandbox. macOS rejects that
# nested sandbox while this process is already inside run_offline. Disable only
# SwiftPM's inner sandbox; the explicit outer deny-network profile remains in
# force for swift and every descendant it launches.
archive_swift_flags=(-Xswiftc -DFUSION_QA_PROFILE)
if [[ "$device_link" == "true" ]]; then
  archive_swift_flags+=(-Xswiftc -DFUSION_QA_DEVICE_LINK)
fi
if [[ "$bundled_node" == "true" ]]; then
  archive_swift_flags+=(-Xswiftc -DFUSION_BUNDLED_NODE_QA)
fi
if [[ "$chatgpt_catalog" == "true" ]]; then
  archive_swift_flags+=(-Xswiftc -DFUSION_CHATGPT_CATALOG_QA)
fi
if [[ "$offline_workflow" == "true" ]]; then
  archive_swift_flags+=(-Xswiftc -DFUSION_OFFLINE_QA_PROFILE)
fi
if [[ "$fake_model" == "true" ]]; then
  archive_swift_flags+=(-Xswiftc -DFUSION_FAKE_MODEL_QA_PROFILE)
fi
if [[ "$render328" == "true" ]]; then
  archive_swift_flags+=(-Xswiftc -DFUSION_RENDER328_QA_PROFILE)
fi
if [[ "$chatstore_69e" == "true" ]]; then
  archive_swift_flags+=(-Xswiftc -DFUSION_CHATSTORE_69E_QA_PROFILE)
fi
if [[ -n "$ssh_reconnect_port" ]]; then
  archive_swift_flags+=(-Xswiftc -DFUSION_SSH_RECONNECT_QA_PROFILE)
fi
if [[ "$custom_catalog" == "true" ]]; then
  archive_swift_flags+=(-Xswiftc -DFUSION_CUSTOM_CATALOG_QA_PROFILE -Xlinker -lsandbox)
fi
if [[ "$visual_preview" == "true" ]]; then
  archive_swift_flags+=(-Xswiftc -DFUSION_VISUAL_QA_PROFILE -Xlinker -lsandbox)
fi
qa_swift_build=(/usr/bin/swift build --disable-sandbox --package-path "$app_root" --build-system native
  --scratch-path "$scratch" --only-use-versions-from-resolved-file)
if [[ -n "${FUSION_SWIFTPM_CACHE:-}" ]]; then
  qa_swift_build+=(--cache-path "$FUSION_SWIFTPM_CACHE")
fi
if [[ -n "${FUSION_SWIFTPM_CONFIG:-}" ]]; then
  qa_swift_build+=(--config-path "$FUSION_SWIFTPM_CONFIG")
fi
if [[ -n "${FUSION_SWIFTPM_SECURITY:-}" ]]; then
  qa_swift_build+=(--security-path "$FUSION_SWIFTPM_SECURITY")
fi
run_offline "${qa_swift_build[@]}" "${archive_swift_flags[@]}" --jobs 1
app_build_dir="$(run_offline "${qa_swift_build[@]}" "${archive_swift_flags[@]}" --show-bin-path)"
app_build_dir="$(cd "$app_build_dir" && pwd -P)"
app_executable="$app_build_dir/$FUSION_EXECUTABLE_NAME"
terminal_source="$app_build_dir/FusionTerminalBootstrap"
terminal_resources="$app_build_dir/SwiftTerm_SwiftTerm.bundle"
terminal_shader="$app_root/TerminalSpike/renderer/.build-deps/SwiftTerm/Sources/SwiftTerm/Apple/Metal/Shaders.metal"
terminal_license="$app_root/TerminalSpike/renderer/Policy/LICENSE"
language_source="$app_build_dir/FusionLanguageServiceHelper"
icon_source="$app_root/Support/Fusion.icns"

[[ -f "$app_executable" && ! -L "$app_executable" && -x "$app_executable" && -s "$app_executable" ]] || \
  packaging_fail "QA Swift build did not produce the expected executable"
if [[ "$linked_macs" == "true" ]]; then
  LC_ALL=C /usr/bin/grep -a -F -q -- '--mac-peer-first-pair' "$app_executable" ||
    packaging_fail "Linked Macs QA pairing entry point is absent from the built executable"
fi
if [[ "$chatgpt_catalog" == "true" ]]; then
  LC_ALL=C /usr/bin/grep -a -F -q 'Fusion ChatGPT Catalog QA' "$app_executable" || \
    packaging_fail "ChatGPT catalog QA entry point is absent from the built executable"
else
  if LC_ALL=C /usr/bin/grep -a -F -q 'Fusion ChatGPT Catalog QA' "$app_executable"; then
    packaging_fail "ordinary QA executable contains the ChatGPT catalog-only entry point"
  else
    marker_status=$?
    [[ "$marker_status" -eq 1 ]] || packaging_fail "could not inspect ordinary QA executable for the ChatGPT catalog-only entry point"
  fi
fi
if [[ "$custom_catalog" == "true" ]]; then
  LC_ALL=C /usr/bin/grep -a -F -q 'Custom catalog QA permits only its pinned 127.0.0.1 fixture.' "$app_executable" || \
    packaging_fail "Custom catalog QA guard is absent from the built executable"
else
  if LC_ALL=C /usr/bin/grep -a -F -q 'Custom catalog QA permits only its pinned 127.0.0.1 fixture.' "$app_executable"; then
    packaging_fail "other QA executable contains the Custom catalog QA guard"
  else
    marker_status=$?
    [[ "$marker_status" -eq 1 ]] || packaging_fail "could not inspect QA executable for the Custom catalog guard"
  fi
fi
[[ -f "$terminal_source" && ! -L "$terminal_source" && -x "$terminal_source" && -s "$terminal_source" ]] || \
  packaging_fail "QA Swift build did not produce the terminal helper"
[[ -f "$language_source" && ! -L "$language_source" && -x "$language_source" && -s "$language_source" ]] || \
  packaging_fail "QA Swift build did not produce the language-service helper"
assert_real_directory_chain "$terminal_resources"
verify_terminal_shader_source "$terminal_shader"
verify_terminal_license "$terminal_license"
verify_app_icon_file "$icon_source"

assert_exact_child_path "$candidate_root" "$bundle" "$bundle_name"
make_new_directory "$bundle"
make_new_directory "$bundle/Contents"
make_new_directory "$bundle/Contents/MacOS"
make_new_directory "$bundle/Contents/Helpers"
make_new_directory "$bundle/Contents/Resources"
make_new_directory "$bundle/Contents/Resources/Licenses"
install_new_regular_file "$app_executable" "$bundle/Contents/MacOS/$FUSION_EXECUTABLE_NAME" 755
install_new_regular_file "$runtime_source" "$bundle/Contents/Resources/fusion-native-runtime.cjs" 644
install_new_regular_file "$icon_source" "$bundle/Contents/Resources/Fusion.icns" 644
install_new_regular_file "$terminal_source" "$bundle/Contents/Helpers/FusionTerminalBootstrap" 755
install_new_regular_file "$language_source" "$bundle/Contents/Helpers/FusionLanguageServiceHelper" 755
install_new_regular_file "$terminal_license" "$bundle/Contents/Resources/Licenses/SwiftTerm-LICENSE.txt" 644
assert_new_path "$bundle/Contents/Resources/SwiftTerm_SwiftTerm.bundle"
make_new_directory "$bundle/Contents/Resources/SwiftTerm_SwiftTerm.bundle"
install_new_regular_file "$terminal_shader" \
  "$bundle/Contents/Resources/SwiftTerm_SwiftTerm.bundle/Shaders.metal" 644
terminal_metallib=""
resolve_terminal_metallib_source terminal_metallib "$terminal_resources"
if [[ -n "$terminal_metallib" ]]; then
  install_new_regular_file "$terminal_metallib" \
    "$bundle/Contents/Resources/SwiftTerm_SwiftTerm.bundle/default.metallib" 644
fi
verify_terminal_bundle_payload "$bundle"
verify_language_service_bundle_payload "$bundle"
verify_app_icon_file "$bundle/Contents/Resources/Fusion.icns"
if [[ -n "$ssh_reconnect_port" ]]; then
  run_offline "$app_root/script/package_remote_helper.sh" --stage "$bundle"
fi

info_plist="$bundle/Contents/Info.plist"
/usr/bin/plutil -create xml1 "$info_plist"
/usr/bin/plutil -insert CFBundleExecutable -string "$FUSION_EXECUTABLE_NAME" "$info_plist"
/usr/bin/plutil -insert CFBundleIdentifier -string "$bundle_id" "$info_plist"
/usr/bin/plutil -insert CFBundleIconFile -string Fusion.icns "$info_plist"
/usr/bin/plutil -insert CFBundleName -string "Fusion Chat QA" "$info_plist"
/usr/bin/plutil -insert CFBundleDisplayName -string "Fusion Chat QA" "$info_plist"
/usr/bin/plutil -insert CFBundlePackageType -string APPL "$info_plist"
/usr/bin/plutil -insert CFBundleShortVersionString -string "$FUSION_EXPECTED_VERSION" "$info_plist"
/usr/bin/plutil -insert CFBundleVersion -string "$FUSION_EXPECTED_BUILD" "$info_plist"
network_description="$FUSION_LOCAL_NETWORK_USAGE_DESCRIPTION"
if [[ "$linked_macs" == "true" ]]; then
  network_description="Fusion uses your local network to find and pair with another Mac when you turn on Linked Macs, and to connect to self-hosted AI model servers you configure."
  /usr/bin/plutil -insert NSBonjourServices -xml '<array><string>_fusion-pair._tcp</string><string>_fusion-peer._tcp</string></array>' "$info_plist"
fi
/usr/bin/plutil -insert NSLocalNetworkUsageDescription -string "$network_description" "$info_plist"
if [[ "$hardened_runtime" == "true" ]]; then
  for usage_key in NSCameraUsageDescription NSMicrophoneUsageDescription; do
    description="$(packaging_plist_value "$app_root/Support/Info.plist" "$usage_key")"
    [[ -n "$description" ]] || packaging_fail "missing release usage description for $usage_key"
    /usr/bin/plutil -insert "$usage_key" -string "$description" "$info_plist"
  done
fi
/usr/bin/plutil -insert NSAppTransportSecurity -xml '<dict/>' "$info_plist"
/usr/bin/plutil -insert NSAppTransportSecurity.NSAllowsLocalNetworking -bool true "$info_plist"
/usr/bin/plutil -insert LSMinimumSystemVersion -string 14.0 "$info_plist"
/usr/bin/plutil -insert NSPrincipalClass -string NSApplication "$info_plist"
/usr/bin/plutil -insert LSBackgroundOnly -bool false "$info_plist"
/usr/bin/plutil -insert LSUIElement -bool false "$info_plist"
/usr/bin/plutil -insert NSHighResolutionCapable -bool true "$info_plist"
/bin/chmod 644 "$info_plist"
[[ -f "$info_plist" && ! -L "$info_plist" ]] || packaging_fail "QA Info.plist is not a regular file"
/usr/bin/plutil -lint "$info_plist" >/dev/null
[[ "$(packaging_plist_value "$info_plist" CFBundleIdentifier)" == "$bundle_id" && \
   "$(packaging_plist_value "$info_plist" CFBundleName)" == "Fusion Chat QA" && \
   "$(packaging_plist_value "$info_plist" CFBundleDisplayName)" == "Fusion Chat QA" && \
   "$(packaging_plist_value "$info_plist" CFBundleIconFile)" == "Fusion.icns" && \
   "$(packaging_plist_value "$info_plist" CFBundleShortVersionString)" == "$FUSION_EXPECTED_VERSION" && \
   "$(packaging_plist_value "$info_plist" CFBundleVersion)" == "$FUSION_EXPECTED_BUILD" && \
   "$(packaging_plist_value "$info_plist" NSLocalNetworkUsageDescription)" == "$network_description" && \
   "$(packaging_plist_value "$info_plist" NSAppTransportSecurity:NSAllowsLocalNetworking)" == "true" ]] || \
  packaging_fail "QA Info.plist does not match the minted identity and current packaging contract"
if /usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes' "$info_plist" >/dev/null 2>&1; then
  packaging_fail "QA Info.plist must not register canonical sign-in URL types"
fi

if [[ -n "$chat_sync_manifest" ]]; then
  /bin/cp "$chat_sync_manifest" "$bundle/Contents/Resources/M114BLoopback.json"
  /bin/chmod 644 "$bundle/Contents/Resources/M114BLoopback.json"
fi
qa_plist="$bundle/Contents/Resources/QAProfile.plist"
/usr/bin/plutil -create xml1 "$qa_plist"
/usr/bin/plutil -insert candidateID -string "$candidate_id" "$qa_plist"
/usr/bin/plutil -insert appRootPath -string "$data_root" "$qa_plist"
/usr/bin/plutil -insert endpoint -string "$endpoint" "$qa_plist"
qa_key_count=3
if [[ -n "$ssh_reconnect_port" ]]; then
  /usr/bin/plutil -insert sshFixturePort -string "$ssh_reconnect_port" "$qa_plist"
  qa_key_count=4
  [[ "$(packaging_plist_value "$qa_plist" sshFixturePort)" == "$ssh_reconnect_port" ]] || \
    packaging_fail "QAProfile.plist does not pin the SSH fixture port"
fi
/bin/chmod 644 "$qa_plist"
[[ -f "$qa_plist" && ! -L "$qa_plist" ]] || packaging_fail "QAProfile.plist is not a regular file"
/usr/bin/plutil -lint "$qa_plist" >/dev/null
[[ "$(packaging_plist_value "$qa_plist" candidateID)" == "$candidate_id" && \
   "$(packaging_plist_value "$qa_plist" appRootPath)" == "$data_root" && \
   "$(packaging_plist_value "$qa_plist" endpoint)" == "$endpoint" ]] || \
  packaging_fail "QAProfile.plist does not contain the frozen QA identity fields"
[[ "$(/usr/bin/grep -c '<key>' "$qa_plist")" == "$qa_key_count" ]] || \
  packaging_fail "QAProfile.plist has unexpected frozen fields"

# The visual preview uses the real workspace with a private profile and a
# process-only sandbox. No host privacy setting or real data permissions change.
# The visual-only entry point applies this policy before constructing stores.
if [[ "$visual_preview" == "true" ]]; then
  /usr/bin/python3 - "$bundle" "$info_plist" "$endpoint" <<'PYVISUAL'
import json, os, pathlib, plistlib, sys
from urllib.parse import urlsplit
bundle, info = map(pathlib.Path, sys.argv[1:3])
endpoint = urlsplit(sys.argv[3])
if endpoint.hostname != "127.0.0.1" or endpoint.port is None:
    raise SystemExit("Visual preview requires an explicit 127.0.0.1 fixture port")
home = os.path.expanduser("~")
policy = '(version 1)\n(allow default)\n(deny network*)\n(allow network-outbound (remote ip "localhost:PORT"))\n(allow network-outbound (remote unix-socket))\n'
policy = policy.replace('PORT', str(endpoint.port))
for path in [home + '/Library/Application Support/com.obsidian-raven.fusion.mac.dev',
             home + '/Library/Application Support/com.obsidian-raven.fusion.mac.app',
             home + '/Library/Application Support/com.obsidian-raven.fusion.mac.dev.git-index',
             home + '/Library/Application Support/Fusion']:
    policy += '(deny file-read* file-write* (subpath ' + json.dumps(path) + '))\n'
(bundle/'Contents/Resources/VisualPreview.sb').write_text(policy)
PYVISUAL
fi

if [[ "$custom_catalog" == "true" ]]; then
  /usr/bin/python3 - "$bundle" "$endpoint" <<'PYCUSTOM'
import json, os, pathlib, sys
from urllib.parse import urlsplit
bundle = pathlib.Path(sys.argv[1])
endpoint = urlsplit(sys.argv[2])
if endpoint.scheme != "http" or endpoint.hostname != "127.0.0.1" or endpoint.port is None:
    raise SystemExit("Custom catalog requires an explicit 127.0.0.1 HTTP fixture port")
home = os.path.expanduser("~")
policy = '(version 1)\n(allow default)\n(deny network*)\n(allow network-outbound (remote ip "localhost:PORT"))\n(allow network-outbound (remote unix-socket))\n'
policy = policy.replace('PORT', str(endpoint.port))
for path in [home + '/Library/Application Support/com.obsidian-raven.fusion.mac.app',
             home + '/Library/Application Support/com.obsidian-raven.fusion.mac.dev',
             home + '/Library/Application Support/Fusion',
             home + '/Library/Preferences/com.obsidian-raven.fusion.mac.app.plist',
             home + '/Library/Preferences/com.obsidian-raven.fusion.mac.dev.plist',
             home + '/Library/Keychains', '/Library/Keychains']:
    policy += '(deny file-read* file-write* (subpath ' + json.dumps(path) + '))\n'
(bundle/'Contents/Resources/CustomCatalog.sb').write_text(policy)
PYCUSTOM
fi

source "$app_root/script/signing_identity.sh"
if [[ "$signing_mode" == "ad-hoc" ]]; then
  codesign_identity="-"
else
  codesign_identity="$(resolve_fusion_signing_identity "$app_root/Support/SigningIdentity.local")"
fi

if [[ "$hardened_runtime" == "true" ]]; then
  sign_fusion_mach_o "$codesign_identity" "$bundle_id.terminal-bootstrap" "$bundle/Contents/Helpers/FusionTerminalBootstrap"
  sign_fusion_mach_o "$codesign_identity" "$bundle_id.language-service" "$bundle/Contents/Helpers/FusionLanguageServiceHelper"
  if [[ "$bundled_node" == "true" ]]; then
    make_new_directory "$bundle/Contents/Resources/Updater"
    stage_node_runtime "$bundle"
    sign_fusion_mach_o "$codesign_identity" "$bundle_id.runtime-node" \
      "$bundle/Contents/Resources/Updater/fusion-node" --entitlements "$app_root/Support/NodeRuntime.entitlements"
  fi
  sign_fusion_mach_o "$codesign_identity" "$bundle_id" "$bundle" --entitlements "$app_root/Support/Browser.entitlements"
else
  /usr/bin/codesign --force --sign "$codesign_identity" \
    --identifier "$bundle_id.terminal-bootstrap" "$bundle/Contents/Helpers/FusionTerminalBootstrap"
  /usr/bin/codesign --force --sign "$codesign_identity" \
    --identifier "$bundle_id.language-service" "$bundle/Contents/Helpers/FusionLanguageServiceHelper"
  /usr/bin/codesign --force --sign "$codesign_identity" --identifier "$bundle_id" "$bundle"
fi
/usr/bin/codesign --verify --deep --strict "$bundle"

parent_info="$(/usr/bin/codesign -d --verbose=4 "$bundle" 2>&1)" || packaging_fail "cannot inspect QA app signature"
exact_path_in_lines "Identifier=$bundle_id" "$parent_info" || packaging_fail "QA app signing identifier differs"
parent_team="$(/usr/bin/sed -n 's/^TeamIdentifier=//p' <<<"$parent_info")"
for entry in FusionTerminalBootstrap:terminal-bootstrap FusionLanguageServiceHelper:language-service; do
  filename="${entry%%:*}"
  suffix="${entry#*:}"
  helper_info="$(/usr/bin/codesign -d --verbose=4 "$bundle/Contents/Helpers/$filename" 2>&1)" || \
    packaging_fail "cannot inspect QA $filename signature"
  exact_path_in_lines "Identifier=$bundle_id.$suffix" "$helper_info" || packaging_fail "QA $filename signing identifier differs"
  helper_team="$(/usr/bin/sed -n 's/^TeamIdentifier=//p' <<<"$helper_info")"
  if [[ "$signing_mode" == "ad-hoc" ]]; then
    exact_path_in_lines 'Signature=adhoc' "$helper_info" || packaging_fail "ad-hoc QA app requires ad-hoc helpers"
  else
    exact_path_in_lines 'Signature=adhoc' "$helper_info" && packaging_fail "configured QA signing produced an ad-hoc helper"
    # All three codesign calls use the exact certificate SHA-1 returned by the
    # reviewed identity selector. Apple-issued identities additionally expose a
    # team to compare. Stable local self-signed identities legitimately report
    # no team, so require that absence consistently instead of rejecting them.
    if [[ -n "$parent_team" && "$parent_team" != "not set" ]]; then
      [[ "$parent_team" == "$helper_team" ]] || packaging_fail "QA helpers must have the app signing team"
    else
      [[ -z "$helper_team" || "$helper_team" == "not set" ]] || \
        packaging_fail "QA helper team metadata differs from the app signature"
    fi
  fi
done
if [[ "$signing_mode" == "ad-hoc" ]]; then
  exact_path_in_lines 'Signature=adhoc' "$parent_info" || packaging_fail "--ad-hoc did not produce an ad-hoc QA app"
else
  exact_path_in_lines 'Signature=adhoc' "$parent_info" && packaging_fail "configured QA signing produced an ad-hoc app"
fi

printf 'QA app: %s\n' "$bundle"
printf 'QA data root (retain across this journey): %s\n' "$data_root"
printf 'QA candidate ID: %s\n' "$candidate_id"
printf 'QA bundle identifier: %s\n' "$bundle_id"
printf 'QA endpoint: %s\n' "$endpoint"
printf 'QA signing: %s (hardened runtime: %s)\n' "$signing_mode" "$hardened_runtime"
printf 'QA isolated visual startup: %s\n' "$visual_preview"
printf 'QA deterministic offline workflow (not whole-app confinement): %s\n' "$offline_workflow"
printf 'QA ChatGPT catalog-only composition: %s\n' "$chatgpt_catalog"
printf 'QA Render328 in-process composition: %s\n' "$render328"
printf 'QA Chatstore69E in-process composition: %s\n' "$chatstore_69e"
printf 'QA Custom catalog composition: %s\n' "$custom_catalog"
if [[ "$device_link" == "true" ]]; then
  printf 'QA device-link fixture composition uses the in-process engine.\n'
fi
printf 'This script did not install, launch, or contact the endpoint.\n'
/usr/bin/shasum -a 256 "$bundle/Contents/MacOS/$FUSION_EXECUTABLE_NAME" \
  "$bundle/Contents/Resources/fusion-native-runtime.cjs" "$info_plist" "$qa_plist"
if [[ "$custom_catalog" == "true" ]]; then
  /usr/bin/shasum -a 256 "$bundle/Contents/Resources/CustomCatalog.sb"
fi
