#!/bin/bash
set -euo pipefail

app_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$app_root/script/packaging_common.sh"
pins="$app_root/Support/RemoteHelper/pins.json"
container_pins="$app_root/Support/RemoteHelper/container-pins.json"
helper_source="$app_root/../../remote-helper"

[[ $# -eq 2 && "$2" == /* ]] || packaging_fail "usage: package_remote_helper.sh --stage|--verify /absolute/path/Fusion.app"
resources="$2/Contents/Resources"
target="$resources/RemoteHelper"
assert_real_directory_chain "$resources"

case "$1" in
  --stage)
    assert_new_path "$target"
    scratch="$(/usr/bin/mktemp -d "$resources/.fusion-helper.XXXXXX")"
    trap '/bin/rm -rf -- "$scratch"' EXIT
    "$helper_source/build.sh" "$scratch/build"
    /bin/mkdir "$target"
    install_new_regular_file "$pins" "$target/pins.json" 644
    install_new_regular_file "$container_pins" "$target/container-pins.json" 644
    for arch in amd64 arm64; do
      install_new_regular_file "$scratch/build/fusion-remote-helper-linux-$arch" \
        "$target/fusion-remote-helper-$arch" 644
    done
    for notice in go-LICENSE go-PATENTS x-sys-LICENSE x-sys-PATENTS; do
      install_new_regular_file "$helper_source/licenses/$notice" "$target/$notice" 644
    done
    ;;
  --verify) ;;
  *) packaging_fail "unknown remote helper packaging action" ;;
esac

assert_real_directory_chain "$target"
for notice in go-LICENSE go-PATENTS x-sys-LICENSE x-sys-PATENTS; do
  [[ -f "$target/$notice" && ! -L "$target/$notice" ]] &&
    /usr/bin/cmp -s "$helper_source/licenses/$notice" "$target/$notice" ||
    packaging_fail "remote helper license or patent notice differs: $notice"
done
/usr/bin/python3 - "$target" "$pins" "$container_pins" <<'PY'
import hashlib
import json
import re
import struct
import sys
from pathlib import Path

root, expected, expected_image = map(Path, sys.argv[1:])
architectures = {"amd64": 62, "arm64": 183}

def read(path, limit):
    if not path.is_file() or path.is_symlink() or not 0 < path.stat().st_size <= limit:
        raise ValueError(f"Invalid remote helper resource: {path.name}")
    return path.read_bytes()

try:
    pins = read(root / "pins.json", 4096)
    if pins != read(expected, 4096):
        raise ValueError("Remote helper release pins differ")
    manifest = json.loads(pins)
    image_pins = read(root / "container-pins.json", 4096)
    if image_pins != read(expected_image, 4096):
        raise ValueError("Container helper release pins differ")
    image = json.loads(image_pins)
    if (image["version"] != manifest["version"]
            or image["image"] != "registry.example.invalid/example-owner/fusion-remote-helper"
            or set(image["artifacts"]) != set(architectures)):
        raise ValueError("Unexpected container release")
    digests = [image["indexDigest"]]
    for artifact in image["artifacts"].values():
        digests.extend([artifact["manifestDigest"], artifact["configDigest"]])
    if any(not re.fullmatch(r"sha256:[0-9a-f]{64}", digest) for digest in digests) or len(set(digests)) != 5:
        raise ValueError("Invalid container release digests")
    if set(manifest["artifacts"]) != set(architectures):
        raise ValueError("Unexpected remote helper architectures")
    for arch, machine in architectures.items():
        artifact = manifest["artifacts"][arch]
        elf = read(root / f"fusion-remote-helper-{arch}", 8 * 1024 * 1024)
        if len(elf) != artifact["bytes"] or hashlib.sha256(elf).hexdigest() != artifact["sha256"]:
            raise ValueError(f"Remote helper digest or size differs: {arch}")
        if elf[:7] != b"\x7fELF\x02\x01\x01" or struct.unpack_from("<HH", elf, 16) != (2, machine):
            raise ValueError(f"Unexpected ELF type or machine: {arch}")
        offset, = struct.unpack_from("<Q", elf, 32)
        entry_size, count = struct.unpack_from("<HH", elf, 54)
        if entry_size != 56 or count == 0 or offset + entry_size * count > len(elf):
            raise ValueError(f"Invalid ELF program headers: {arch}")
        if any(struct.unpack_from("<I", elf, offset + entry_size * i)[0] in (2, 3) for i in range(count)):
            raise ValueError(f"Remote helper has a dynamic loader: {arch}")
except (KeyError, OSError, ValueError, struct.error) as error:
    sys.exit(str(error))
print(f"Remote helper v{manifest['version']}: both static ELF architectures and the OCI index match release pins")
PY
