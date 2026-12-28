#!/usr/bin/env bash
set -euo pipefail
# Read a single password from stdin. Only its digest goes into the ACL.
output=${1:?Expected output ACL path}
password=$(cat)
if [[ -z $password ]]; then
  echo 'Empty web-bff password' >&2
  exit 1
fi
[[ $password != *$'\n'* && $password != *$'\r'* ]]
hash=$(printf %s "$password" | sha256sum)
tmp=$(mktemp -- "$output.tmp.XXXXXXXX")
trap 'rm -f -- "$tmp"' EXIT
echo 'user default off' >"$tmp"
printf 'user web-bff on #%s %s %s\n' "${hash%% *}" \
  '~spring:session:sessions:* ~web-bff:profile-lock:* ~web-bff:logout:* ~bff:registration:* ~bff:{registration-limit}:*' \
  '+ping +get +mget +set +del +exists +rename +hgetall +hget +hset +hdel +hexists +pexpireat +pexpire +pttl +type +incr +time +eval +evalsha' >>"$tmp"
mv -fT -- "$tmp" "$output"
