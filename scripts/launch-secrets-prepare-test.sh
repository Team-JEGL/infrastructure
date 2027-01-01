#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
prepare() { bash scripts/launch-secrets-prepare.sh "$@" >"$work/out" 2>&1; }
prepare "$work/offline"
[[ $(grep -c '^Pending external input:' "$work/out") == 2 ]]
for name in resend.secret tunnel.token; do
  [[ ! -e $work/offline/secrets/$name ]]
  openssl rand -hex 32 >"$work/$name"
done
prepare "$work/full" "$work"
for name in resend.secret tunnel.token; do
  cmp "$work/$name" "$work/full/secrets/$name"
done
while read -r file _; do
  [[ $file == '#'* ]] && continue
  staged=$work/full/secrets/$file
  [[ -s $staged && $(stat -c %a "$staged") == 600 ]]
  if grep -Fqf "$staged" "$work/out"; then exit 1; fi
done <config/launch/secrets.tsv
[[ $(wc -l <"$work/out") == 1 ]]
if prepare "$work/full"; then exit 1; fi
echo 'PASS offline staging, synthetic inputs, private modes, no disclosure, no overwrite'
