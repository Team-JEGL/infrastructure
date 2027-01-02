#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
export GOTOOLCHAIN=local GOENV=off GOFLAGS='' CGO_ENABLED=0 GOARCH=amd64 GOAMD64=v1
test "$(go env GOVERSION)" = go1.26.12
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp ../approve.html server.go main_windows.go "$stage/"
(
 cd "$stage"
 echo "$(awk -F'"' '/^const digest =/{print $2}' server.go)  approve.html" | sha256sum -c -
 GOOS=windows go build -trimpath -buildvcs=false -ldflags='-H windowsgui -s -w -buildid=' -o MN56.exe server.go main_windows.go
)
cp "$stage/MN56.exe" "${1:-MN56.exe}"
sha256sum "${1:-MN56.exe}"
