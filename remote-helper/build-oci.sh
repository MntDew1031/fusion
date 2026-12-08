#!/bin/sh
set -eu
if [ "$#" -ne 2 ]; then
    printf 'Usage: %s HELPER_BINARY_DIRECTORY EMPTY_OUTPUT_DIRECTORY\n' "$0" >&2
    exit 2
fi
binaries=$(cd "$1" && pwd -P)
mkdir -p "$2"
output=$(cd "$2" && pwd -P)
if [ -n "$(ls -A "$output")" ]; then
    printf 'OCI output directory must be empty.\n' >&2
    exit 2
fi
cd "$(dirname "$0")"
context=$(mktemp -d "${TMPDIR:-/tmp}/fusion-helper-oci.XXXXXX")
trap 'rm -rf "$context"' EXIT HUP INT TERM
mkdir -p "$context/run/fusion-helper"
cp "$binaries/fusion-remote-helper-linux-amd64" "$binaries/fusion-remote-helper-linux-arm64" "$context/"
cp Dockerfile "$context/"
docker buildx build --builder desktop-linux --no-cache --platform linux/amd64,linux/arm64 \
    --build-arg SOURCE_DATE_EPOCH=0 --provenance=false --sbom=false \
    --output "type=oci,dest=$context/image.tar,rewrite-timestamp=true" "$context"
python3 package-oci.py "$context/image.tar" "$output"
cp -R licenses "$output/licenses"
