#!/usr/bin/env bash
set -euo pipefail
# Read a single password from stdin. Only its digest goes into the ACL.
password=$(cat)
[[ -n $password && $password != *$'\n'* && $password != *$'\r'* ]]
hash=$(printf %s "$password" | sha256sum)
echo 'user default off'
printf 'user web-bff on #%s %s %s\n' "${hash%% *}" \
  '~spring:session:sessions:* ~web-bff:profile-lock:* ~web-bff:logout:* ~bff:registration:* ~bff:{registration-limit}:*' \
  '+ping +get +mget +set +del +exists +rename +hgetall +hget +hset +hdel +hexists +pexpireat +pexpire +pttl +type +incr +time +eval +evalsha'
