#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
    printf 'Usage: %s OUTPUT_DIRECTORY\n' "$0" >&2
    exit 2
fi
mkdir -p "$1"
output=$(cd "$1" && pwd -P)
if [ -n "$(ls -A "$output")" ]; then
    printf 'The helper build output directory must be empty.\n' >&2
    exit 2
fi
cd "$(dirname "$0")"

export GOTOOLCHAIN=local GOENV=off GOWORK=off GOFLAGS= GOEXPERIMENT=
go_bin=${GO:-go}
version=$("$go_bin" version)
case "$version" in
    "go version go1.27.4 "*) ;;
    *) printf 'Fusion remote helper requires Go 1.27.4.\n' >&2; exit 2 ;;
esac
printf '%s\n' "$version" > "$output/GO-VERSION.txt"
for arch in amd64 arm64; do
    GOOS=linux GOARCH=$arch GOAMD64=v1 GOARM64=v8.0 CGO_ENABLED=0 \
        "$go_bin" build -mod=readonly -trimpath -buildvcs=false -ldflags='-buildid= -s -w' \
        -o "$output/fusion-remote-helper-linux-$arch" .
done
(cd "$output" && shasum -a 256 fusion-remote-helper-linux-amd64 fusion-remote-helper-linux-arm64 > SHA256SUMS)
