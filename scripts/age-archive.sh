#!/usr/bin/env bash
# Verify exactly the native archive in the supplied temporary directory.
set -euo pipefail
case "$(uname -m)" in
  x86_64|amd64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) echo 'Unsupported age architecture' >&2; exit 1 ;;
esac
archive=age-v1.2.1-linux-$arch.tar.gz
if [[ $# == 0 ]]; then
  printf '%s\n' "$archive"
  exit
fi
[[ $# == 1 ]]
pins=$(realpath "$(dirname "$0")/age.sha256")
cd -- "$1"
awk -v file="$archive" '$2 == file {print; n++} END {if (n != 1) exit 1}' "$pins" |
  sha256sum --strict -c -
