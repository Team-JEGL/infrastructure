#!/usr/bin/env bash
# Checks a prepared LAUNCH_SECRET_DIR against config/launch/secrets.tsv. Run as root because the
# files are readable only by their service. Prints file names and problems, never contents.
set -euo pipefail
dir=$(realpath -- "${1:?Supply LAUNCH_SECRET_DIR}")
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
failures=0
problem() { printf '%s: %s\n' "$1" "$2" >&2; failures=$((failures + 1)); }

while IFS=$'\t' read -r file owner group mode _ content; do
  [[ $file != '#'* ]] || continue
  path=$dir/$file
  if [[ ! -f $path || -L $path || ! -s $path ]]; then
    problem "$file" 'missing, empty or not a regular file'
    continue
  fi
  actual=$(stat -c '%u %g %04a' -- "$path")
  [[ $actual == "$owner $group $mode" ]] || problem "$file" "is $actual, expected $owner $group $mode"
  if [[ $content =~ SAN\ ([a-z.-]+) ]]; then
    openssl verify -CAfile "$dir/ca.crt" -untrusted "$path" -verify_hostname "${BASH_REMATCH[1]}" "$path" >/dev/null 2>&1 ||
      problem "$file" "not a valid certificate for ${BASH_REMATCH[1]} under ca.crt"
    cmp -s <(openssl x509 -in "$path" -noout -pubkey) <(openssl pkey -in "${path%.crt}.key" -pubout 2>/dev/null) ||
      problem "$file" 'does not match its private key'
  fi
done <"$root/config/launch/secrets.tsv"

# web-bff and Auth accept every certificate of this CA, so it must not have signed anything else.
clients=$dir/bff-client-ca.crt
certificate() { # FILE: its client certificate
  if [[ $1 == *.p12 ]]; then openssl pkcs12 -in "$dir/$1" -passin pass:changeit -clcerts -nokeys 2>/dev/null; else cat -- "$dir/$1"; fi
}
private_key() { # FILE: the matching key
  if [[ $1 == *.p12 ]]; then openssl pkcs12 -in "$dir/$1" -passin pass:changeit -nocerts -nodes 2>/dev/null; else cat -- "$dir/${1%.crt}.key"; fi
}
declare -A holders=()
for file in edge-client.crt auth-client.p12 web-bff-probe.p12 user-client.p12 notification-client.p12; do
  [[ -s $dir/$file ]] || continue
  certificate "$file" | openssl verify -CAfile "$clients" -no-CApath -purpose sslclient >/dev/null 2>&1 ||
    problem "$file" 'not a valid client certificate under bff-client-ca.crt'
  public=$(certificate "$file" | openssl x509 -noout -pubkey 2>/dev/null) || public=
  [[ -n $public && $public == "$(private_key "$file" | openssl pkey -pubout 2>/dev/null)" ]] ||
    problem "$file" 'does not match its private key'
  [[ -z ${holders[_$public]:-} ]] || problem "$file" "shares its key with ${holders[_$public]}"
  holders[_$public]=$file
done
for file in "$dir"/*.crt; do
  [[ $file != "$clients" && $file != "$dir/edge-client.crt" ]] || continue
  if openssl verify -CAfile "$clients" -no-CApath -partial_chain "$file" >/dev/null 2>&1; then
    problem "${file##*/}" 'is accepted by bff-client-ca.crt, which must sign client certificates only'
  fi
done

python3 "$root/scripts/launch-jwks.py" check "$dir"
(( failures == 0 )) || exit 1
echo 'Secret files match config/launch/secrets.tsv'
