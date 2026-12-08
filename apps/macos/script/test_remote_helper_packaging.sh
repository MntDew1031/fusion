#!/bin/bash
set -euo pipefail

script_root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
scratch="$(/usr/bin/mktemp -d /private/tmp/fusion-helper-package.XXXXXX)"
trap '/bin/rm -rf -- "$scratch"' EXIT
app="$scratch/Fusion.app"
resources="$app/Contents/Resources"
mkdir -p "$resources"

"$script_root/package_remote_helper.sh" --stage "$app"
"$script_root/package_remote_helper.sh" --verify "$app"

refuses() {
  if "$script_root/package_remote_helper.sh" --verify "$app" > "$scratch/failure.log" 2>&1; then
    printf 'Expected remote helper packaging refusal: %s\n' "$1" >&2
    exit 1
  fi
}

artifact="$resources/RemoteHelper/fusion-remote-helper-amd64"
mv "$artifact" "$scratch/amd64"
refuses missing
ln -s "$scratch/amd64" "$artifact"
refuses symlink
rm "$artifact"
cp "$resources/RemoteHelper/fusion-remote-helper-arm64" "$artifact"
refuses wrong-build
mv "$scratch/amd64" "$artifact"
image_pins="$resources/RemoteHelper/container-pins.json"
mv "$image_pins" "$scratch/container-pins.json"
refuses missing-image-pin
ln -s "$scratch/container-pins.json" "$image_pins"
refuses symbolic-image-pin
rm "$image_pins"
printf '{"version":"1.5.0","indexDigest":"sha256:wrong"}\n' > "$image_pins"
refuses changed-image-pin
mv "$scratch/container-pins.json" "$image_pins"
"$script_root/package_remote_helper.sh" --verify "$app"
printf 'Remote helper packaging accepted exact ELF and OCI pins and refused invalid payloads.\n'
